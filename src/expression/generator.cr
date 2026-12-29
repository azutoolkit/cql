require "./expressions"
require "./visitor"

module Expression
  class Generator
    include Visitor
    @dialect : BaseDialect
    getter params : Array(DB::Any) = [] of DB::Any
    getter query : String = ""

    def initialize(@adapter : CQL::Adapter = CQL::Adapter::SQLite, @quote_identifiers : Bool = false)
      @dialect = @adapter.dialect
    end

    # A table, column or alias name as it appears in SQL: quoted when the
    # schema opted in, verbatim otherwise.
    private def ident(name) : String
      @quote_identifiers ? @dialect.quote_identifier(name.to_s) : name.to_s
    end

    # Tables and columns keep their quoted names (see `CQL::QuotedNameCache`).
    private def ident(table : CQL::Table) : String
      @quote_identifiers ? table.__quoted_name(@dialect, table.table_name) : table.table_name.to_s
    end

    private def ident(column : CQL::BaseColumn) : String
      @quote_identifiers ? column.__quoted_name(@dialect, column.name) : column.name.to_s
    end

    # An alias that is just the table's name is quoted like the table.
    private def alias_ident(alias_name : String, table : CQL::Table?) : String
      return ident(alias_name) unless table && @quote_identifiers
      table.table_name.to_s == alias_name ? ident(table) : ident(alias_name)
    end

    # Visits only append to the parameters; `reset` (called by every `to_sql`)
    # is the one place they are cleared, so subqueries keep the outer values.
    property binding : CQL::Binding? = nil

    def reset
      @binding = nil
      @params.clear
      @query = ""
    end

    # Get the appropriate placeholder based on the current parameter index
    # This delegates to the dialect's placeholder_format method
    private def placeholder : String
      @dialect.placeholder_format(@params.size)
    end

    # A statement's clauses write into its one builder through `write(node, io)` instead of each
    # building a String that its parent copies. A node type without its own `write` falls back to
    # its String `visit`; the `visit` of a node that has one is a shim over it.
    private def write(node : Node, io : IO) : Nil
      io << node.accept(self)
    end

    # Defines the String `visit` of each type as a shim over its `write`. A listed type without its
    # own `write` would reach the fallback above, which calls `visit` again, so that fails to compile.
    private macro visit_through_write(*types)
      {% for type in types %}
        def visit(node : {{type}}) : String
          String.build { |io| write(node, io) }
        end
      {% end %}

      macro finished
        \{% for type in {{types}} %}
          \{% unless @type.methods.any? { |method| method.name == "write" && method.args.first.restriction.resolve.id == type.id } %}
            \{% raise "#{@type} lists #{type} in visit_through_write but defines no write(node : #{type}, io)" %}
          \{% end %}
        \{% end %}
      end
    end

    # Query and the statements (Insert, Update, Delete) define `visit` themselves, since it also sets
    # `@query`; so do columns (see `column_sql`).
    visit_through_write Join, Where, Having, From, Table, Subquery, GroupBy, OrderBy,
      And, Or, Not, Compare, CompareCondition, Between, InCondition, InSelect, Exists, Is, IsNot, Raw, Cte,
      Setter

    def visit(node : Query) : String
      @query = String.build { |io| write(node, io) }
    end

    private def write(node : Query, io : IO) : Nil
      if binding = node.binding
        raise CQL::Error.new("Cannot combine queries from different bindings") unless binding == @binding
      end
      write_with_clause(node, io)
      io << "SELECT "
      node.optimizer_hints.try { |hints| io << @dialect.format_optimizer_hints(hints) }
      io << "DISTINCT " if node.distinct? && node.distinct_on.empty?
      io << @dialect.format_distinct_on(node.distinct_on.map(&.accept(self))) unless node.distinct_on.empty?
      write_select_list(node, io)
      write(node.from, io)
      node.joins.each { |join| write(join, io) }
      node.where.try { |where| write(where, io) }
      node.group_by.try { |group_by| write(group_by, io) }
      node.having.try { |having| write(having, io) }
      node.order_by.try { |order_by| write(order_by, io) }
      node.limit.try { |limit| write(limit, io) }
      node.lock.try { |lock| io << @dialect.format_lock(lock) }
      node.annotations.try &.each { |comment| io << @dialect.format_annotation(comment) }
    end

    # Columns, then select expressions (aggregates, window functions) with their optional
    # `AS alias`; `*` when there are neither.
    private def write_select_list(node : Query, io : IO) : Nil
      if node.columns.empty? && node.select_expressions.empty?
        io << "*"
        return
      end

      node.columns.each_with_index do |column, index|
        io << ", " if index > 0
        write(column, io)
      end
      node.select_expressions.each_with_index do |expression, index|
        io << ", " if index > 0 || !node.columns.empty?
        write(expression, io)
        expression.as_name.try { |name| io << " AS " << ident(name) }
      end
    end

    private def write(node : Join, io : IO) : Nil
      io << @dialect.join_keyword(node.join_type)
      write(node.table, io)
      return if node.join_type.cross?
      io << " ON "
      write(node.condition, io)
    end

    def visit(node : Insert) : String
      columns = if node.query.nil?
                  node.columns
                else
                  node.query.not_nil!.columns
                end

      @query = String.build do |io|
        io << "INSERT INTO "
        write(node.table, io)

        if q = node.query
          raise ArgumentError.new("ON CONFLICT is not supported with INSERT ... SELECT") if node.conflict
          write_insert_columns(columns, io)
          io << " "
          write(q, io)
        elsif columns.empty?
          raise ArgumentError.new("ON CONFLICT needs at least one inserted column") if node.conflict
          io << default_values(node)
        else
          write_insert_columns(columns, io)
          write_values(node.values, io)
          node.conflict.try { |conflict| write(conflict, io) }
        end

        io << @dialect.format_returning(node.back.map(&.accept(self))) unless node.back.empty?
      end
    end

    private def write_insert_columns(columns, io : IO) : Nil
      io << " ("
      columns.each_with_index do |col, i|
        io << ", " if i > 0
        io << ident(col.column)
      end
      io << ")"
    end

    # An INSERT without columns stores one row of defaults; without a row it stores nothing and is refused.
    private def default_values(node : Insert) : String
      raise ArgumentError.new("INSERT needs values or a query") if node.values.empty?
      raise ArgumentError.new("INSERT without columns takes one row") if node.values.size > 1
      @dialect.format_default_values
    end

    def visit(node : Delete) : String
      @query = String.build do |io|
        target = node.table.accept(self)
        io << "DELETE FROM " << target
        node.using.try { |using| io << @dialect.format_delete_using(target, using.accept(self)) }
        node.where.try { |where| write(where, io) }
        if !node.back.empty?
          column_names = node.back.map(&.accept(self))
          io << @dialect.format_delete_returning(column_names)
        end
      end
    end

    # Values are bound row by row, so `$n` numbering runs across the rows.
    private def write_values(rows : Array(Array(DB::Any)), io : IO) : Nil
      return if rows.empty?
      io << " VALUES "
      rows.each_with_index do |row, row_index|
        io << ", " if row_index > 0
        io << '('
        bind_row(row, io)
        io << ')'
      end
    end

    # Binds a row's values in one step; each placeholder is its value's 1-based position in the
    # parameters, as `bind` gives it.
    private def bind_row(row : Array(DB::Any), io : IO) : Nil
      first = @params.size
      @params.concat(row)
      row.each_index do |index|
        io << ", " if index > 0
        io << @dialect.placeholder_format(first + index + 1)
      end
    end

    private def write(node : Where, io : IO) : Nil
      io << " WHERE "
      write(node.condition, io)
    end

    def visit(node : Column) : String
      column_sql(node)
    end

    def visit(node : BaseColumn) : String
      column_sql(node)
    end

    def visit(node : TypedColumn) : String
      column_sql(node)
    end

    # A column on its own, as the dialect hooks that take a String (LIKE, IS NULL, aggregates) need
    # it: one exactly sized String, where `String.build` would reserve a larger buffer.
    private def column_sql(node : BaseColumn) : String
      qualifier, name = column_parts(node)
      qualifier ? "#{qualifier}.#{name}" : name
    end

    private def write(node : BaseColumn, io : IO) : Nil
      qualifier, name = column_parts(node)
      io << qualifier << '.' if qualifier
      io << name
    end

    # `{alias or table, column}` for a column reference; `{nil, "*"}` for a bare `*`, which the
    # query builder expands when specific tables are needed.
    private def column_parts(node : BaseColumn) : {String?, String}
      column_name = node.column.name
      name = column_name == :* ? "*" : ident(node.column)
      if alias_name = node.alias_name
        {alias_ident(alias_name, node.column.table), name}
      elsif column_name == :*
        {nil, name}
      else
        table = node.column.table
        raise "Internal Error: Column expression missing table context and no alias provided" unless table
        {ident(table), name}
      end
    end

    private def write(node : And, io : IO) : Nil
      write_junction(node.left, " AND ", node.right, io)
    end

    private def write(node : Or, io : IO) : Nil
      write_junction(node.left, " OR ", node.right, io)
    end

    private def write_junction(left : Condition, keyword : String, right : Condition, io : IO) : Nil
      io << "("
      write(left, io)
      io << ")" << keyword << "("
      write(right, io)
      io << ")"
    end

    # Always parenthesized: `NOT a AND b` would negate only `a`.
    private def write(node : Not, io : IO) : Nil
      io << "NOT ("
      write(node.condition, io)
      io << ")"
    end

    private def write(node : Compare, io : IO) : Nil
      write(node.left, io)
      io << ' ' << node.operator << ' ' << bind(node.right)
    end

    # Either side is a column or condition (written) or a value (bound).
    private def write(node : CompareCondition, io : IO) : Nil
      write_operand(node.left, io)
      io << ' ' << node.operator << ' '
      write_operand(node.right, io)
    end

    private def write_operand(operand, io : IO) : Nil
      case operand
      when BaseColumn, Condition then write(operand, io)
      else                            io << bind(operand.as(DB::Any))
      end
    end

    private def write(node : Cte, io : IO) : Nil
      io << ident(node.name) << " AS ("
      write(node.statement, io)
      io << ")"
    end

    private def write_with_clause(node : Query, io : IO) : Nil
      return if node.ctes.empty?
      io << "WITH "
      io << "RECURSIVE " if node.recursive?
      node.ctes.each_with_index do |cte, index|
        io << ", " if index > 0
        write(cte, io)
      end
      io << ' '
    end

    def visit(node : WindowFunction) : String
      clauses = [partition_clause(node), node.order_by.try(&.accept(self).strip), node.frame.try { |frame| frame_clause(frame) }]
      "#{window_call(node)} OVER (#{clauses.compact.join(" ")})"
    end

    private def window_call(node : WindowFunction) : String
      column = node.column.try(&.accept(self)) || (node.kind.count? ? "*" : nil)
      arguments = node.kind.ntile? ? [node.argument] : [column, node.argument]
      "#{node.kind.to_sql}(#{arguments.compact.join(", ")})"
    end

    private def partition_clause(node : WindowFunction) : String?
      "PARTITION BY #{node.partition_by.join(", ", &.accept(self))}" unless node.partition_by.empty?
    end

    private def frame_clause(frame : Frame) : String
      "#{frame.unit.to_s.upcase} BETWEEN #{frame_bound(frame.from)} AND #{frame_bound(frame.to)}"
    end

    private def frame_bound(bound : Frame::Bound) : String
      case bound
      in Symbol then bound.to_s.tr("_", " ").upcase
      in Int32  then bound.zero? ? "CURRENT ROW" : "#{bound.abs} #{bound < 0 ? "PRECEDING" : "FOLLOWING"}"
      end
    end

    def visit(node : JsonEquals) : String
      column = node.column.accept(self)
      path = bind(@dialect.json_path_param(node.path))
      "#{@dialect.format_json_text(column, path)} = #{bind(@dialect.json_text_value(node.value))}"
    end

    def visit(node : JsonContains) : String
      @dialect.format_json_contains(node.column.accept(self), bind(node.json))
    end

    def visit(node : GeoWithin) : String
      column = node.column.accept(self)
      @dialect.format_geo_within(column, bind(node.longitude), bind(node.latitude), bind(node.meters))
    end

    def visit(node : OnConflict) : String
      target = node.target.map { |column| ident(column.column) }
      return @dialect.format_on_conflict_nothing(target) if node.do_nothing?

      refreshed = node.refreshed.map { |column| name = ident(column.column); "#{name} = #{@dialect.excluded_reference(name)}" }
      @dialect.format_on_conflict_update(target, refreshed + node.assignments.map(&.accept(self)))
    end

    def visit(node : SetOperation) : String
      @query = "#{set_operand(node.left)} #{node.operator.to_sql} #{set_operand(node.right)}"
    end

    # Operands that are themselves set operations, or that carry ORDER BY /
    # LIMIT, are grouped so those clauses stay on the operand and the chain keeps
    # its left-to-right meaning (INTERSECT otherwise binds tighter).
    private def set_operand(node : Statement) : String
      sql = node.accept(self)
      node.needs_grouping_as_operand? ? @dialect.wrap_compound_operand(sql) : sql
    end

    private def write(node : Raw, io : IO) : Nil
      node.fragments.each_with_index do |fragment, index|
        io << fragment
        append_binding(io, node.bindings[index]) if index < node.bindings.size
      end
    end

    # Binds one value, or a comma-separated list of placeholders for an array.
    private def append_binding(sql : IO, value : Raw::Value) : Nil
      case value
      when Array then value.join(sql, ", ") { |item, io| io << bind(item) }
      else            sql << bind(value)
      end
    end

    private def bind(value : DB::Any) : String
      @params << value
      placeholder
    end

    private def write(node : Between, io : IO) : Nil
      write(node.column, io)
      io << " BETWEEN " << bind(node.low) << " AND " << bind(node.high)
    end

    def visit(node : Like) : String
      column = node.column.accept(self)
      node.insensitive? ? @dialect.format_ilike(column, bind(node.value)) : @dialect.format_like(column, bind(node.value))
    end

    def visit(node : EqualsIgnoreCase) : String
      @dialect.format_equal_ignore_case(node.column.accept(self), bind(node.value))
    end

    def visit(node : NotLike) : String
      column = node.column.accept(self)
      node.insensitive? ? @dialect.format_not_ilike(column, bind(node.value)) : @dialect.format_not_like(column, bind(node.value))
    end

    def visit(node : EscapedLike) : String
      @dialect.format_like(node.column.accept(self), bind(node.pattern)) + @dialect.format_like_escape(EscapedLike::ESCAPE)
    end

    # An empty list matches no row; `IN ()` is a syntax error on PostgreSQL and MySQL. A nil in the list matches NULL,
    # which `IN (NULL)` never does (and `NOT IN (1, NULL)` matches no row at all).
    private def write(node : InCondition, io : IO) : Nil
      values = node.values
      return io << "1 = 0" if values.empty?
      return write_in_list(node.column, values, io) unless values.any?(&.nil?)

      null = IsNull.new(node.column)
      values = values.reject(&.nil?)
      return io << null.accept(self) if values.empty?
      io << '('
      write_in_list(node.column, values, io)
      io << " OR " << null.accept(self) << ')'
    end

    private def write_in_list(column : BaseColumn, values : Array(DB::Any), io : IO) : Nil
      write(column, io)
      io << " IN ("
      values.each_with_index do |value, index|
        io << ", " if index > 0
        io << bind(value)
      end
      io << ")"
    end

    private def write(node : OrderBy, io : IO) : Nil
      return if node.orders.empty?
      io << " ORDER BY "
      node.orders.each_with_index do |(column, ordering), index|
        io << ", " if index > 0
        io << @dialect.format_order_term(order_expression(column, ordering), ordering.direction, ordering.nulls)
      end
    end

    # The column, or for `in_order_of` its rank among the values: `CASE column WHEN ? THEN 0 ... ELSE n END`.
    private def order_expression(column : BaseColumn, ordering : Ordering) : String
      String.build do |io|
        values = ordering.values
        unless values
          write(column, io)
          next
        end
        io << "CASE "
        write(column, io)
        values.each_with_index { |value, rank| io << " WHEN " << bind(value) << " THEN " << rank }
        io << " ELSE " << values.size << " END"
      end
    end

    private def write(node : GroupBy, io : IO) : Nil
      return if node.columns.empty?
      io << " GROUP BY "
      node.columns.each_with_index do |column, index|
        io << ", " if index > 0
        write(column, io)
      end
    end

    private def write(node : InSelect, io : IO) : Nil
      write(node.column, io)
      io << " IN ("
      write(node.query, io)
      io << ")"
    end

    private def write(node : Exists, io : IO) : Nil
      io << "EXISTS ("
      write(node.sub_query, io)
      io << ")"
    end

    private def write(node : Having, io : IO) : Nil
      io << " HAVING "
      write(node.condition, io)
    end

    def visit(node : Limit) : String
      unless node.limit
        # OFFSET with no LIMIT: the dialect decides how to express "unbounded".
        return @dialect.format_offset_only(bind(node.offset.not_nil!))
      end

      limit_placeholder = bind(node.limit)

      offset_placeholder = nil
      if node.offset
        offset_placeholder = bind(node.offset)
      end

      @dialect.format_limit_offset(limit_placeholder, offset_placeholder)
    end

    def visit(node : Top) : String
      String.build do |string|
        string << "TOP "
        string << node.count.to_s
      end
    end

    private def write(node : From, io : IO) : Nil
      io << " FROM "
      node.tables.each_with_index do |table, index|
        io << ", " if index > 0
        write(table, io)
      end
    end

    # `AS alias` only when the alias differs from the table name.
    private def write(node : Table, io : IO) : Nil
      table_name = node.table.table_name.to_s
      io << ident(node.table)
      alias_name = node.alias_name
      io << " AS " << ident(alias_name) if alias_name && alias_name != table_name
    end

    private def write(node : Subquery, io : IO) : Nil
      io << "("
      write(node.statement, io)
      io << ") AS " << ident(node.alias_name)
    end

    def visit(node : Null) : String
      String.build do |string|
        string << "NULL"
        if column = node.column
          string << column.accept(self)
        end
      end
    end

    private def write(node : Is, io : IO) : Nil
      write(node.column, io)
      io << " IS " << bind(node.value)
    end

    def visit(node : IsNull) : String
      # Column node handles alias
      @dialect.format_is_null(node.column.accept(self))
    end

    private def write(node : IsNot, io : IO) : Nil
      write(node.column, io)
      io << " IS NOT " << bind(node.value)
    end

    def visit(node : IsNotNull) : String
      # Column node handles alias
      @dialect.format_is_not_null(node.column.accept(self))
    end

    def visit(node : EmptyNode) : String
      ""
    end

    def visit(node : AliasedColumn) : String
      column_sql(node.column)
    end

    def visit(node : Count) : String
      # COUNT(*) for the special '*' placeholder, otherwise the column (alias-aware)
      counted = node.column.column.name == :* ? "*" : node.column.accept(self)
      @dialect.format_count(node.distinct? ? "DISTINCT #{counted}" : counted)
    end

    def visit(node : Max) : String
      # Column node handles alias
      @dialect.format_max(node.column.accept(self))
    end

    def visit(node : Min) : String
      # Column node handles alias
      @dialect.format_min(node.column.accept(self))
    end

    def visit(node : Avg) : String
      # Column node handles alias
      average = @dialect.format_avg(node.column.accept(self))
      node.plain? ? @dialect.float_average(average) : average
    end

    def visit(node : Sum) : String
      # Column node handles alias
      sum = @dialect.format_sum(node.column.accept(self))
      node.plain? ? @dialect.integer_sum(sum) : sum
    end

    private def write(node : Setter, io : IO) : Nil
      io << ident(node.column.column) << " = " << bind(node.value)
    end

    private def write(node : Increment, io : IO) : Nil
      name = ident(node.column.column)
      io << name << " = COALESCE(" << name << ", 0) + " << bind(node.value)
    end

    def visit(node : Update) : String
      @query = String.build do |io|
        io << "UPDATE "
        write(node.table, io)
        io << " SET "
        raise ArgumentError.new("UPDATE needs at least one column to set") if node.setters.empty?
        node.setters.each_with_index do |setter, index|
          io << ", " if index > 0
          write(setter, io)
        end
        node.where.try { |where| write(where, io) }
        if !node.back.empty?
          column_names = node.back.map(&.accept(self))
          io << @dialect.format_update_returning(column_names)
        end
      end
    end

    def visit(node : CreateIndex) : String
      index = node.index
      keys = index.keys.map { |key| key.is_a?(Symbol) ? ident(key) : @dialect.index_expression(key) }
      @query = @dialect.create_index_statement(ident(validate_index_name!(index.index_name)), ident(index.table), keys,
        index.unique?, if_not_exists: node.if_not_exists?, where: index.where, concurrently: node.concurrently?)
    end

    def visit(node : CreateTable) : String
      @query = String.build do |string|
        string << @dialect.create_table_prefix(ident(node.table))
        string << " (" # Start columns/constraints definition

        definitions = [] of String

        # Define columns
        columns_sql = node.table.columns.map do |_, column|
          if column.is_a?(CQL::PrimaryKey)
            @dialect.auto_increment_primary_key(column, column.type, @quote_identifiers)
          else
            column_definition(column)
          end
        end
        definitions.concat(columns_sql)

        node.table.composite_primary_key.try do |key|
          key.each { |column| validate_column!(column) }
          definitions << @dialect.define_primary_key(key, @quote_identifiers)
        end

        # Define foreign keys (if any)
        unless node.table.foreign_keys.empty?
          fks_sql = node.table.foreign_keys.map do |foreign_key|
            validate_foreign_key!(foreign_key)
            @dialect.define_foreign_key(foreign_key, @quote_identifiers) + deferrable(foreign_key)
          end
          definitions.concat(fks_sql)
        end

        # Define unique constraints (if any)
        unless node.table.unique_constraints.empty?
          unique_sql = node.table.unique_constraints.map do |unique_constraint|
            validate_optional!(unique_constraint.name, "unique constraint name")
            unique_constraint.columns.each { |col| validate_column!(col) }
            @dialect.define_unique_constraint(unique_constraint, @quote_identifiers)
          end
          definitions.concat(unique_sql)
        end

        # Define check constraints (if any)
        unless node.table.check_constraints.empty?
          check_sql = node.table.check_constraints.map do |check_constraint|
            validate_optional!(check_constraint.name, "check constraint name")
            @dialect.define_check_constraint(check_constraint, @quote_identifiers)
          end
          definitions.concat(check_sql)
        end

        string << definitions.join(", ")

        string << ")" # End columns/constraints definition
        node.table.table_comment.try { |comment| string << @dialect.create_table_comment(comment) }
      end
    end

    def visit(node : DropTable) : String
      @query = @dialect.drop_table(ident(node.table))
    end

    def visit(node : TruncateTable) : String
      @query = @dialect.truncate_table(ident(node.table))
    end

    # Add support for AlterTable
    def visit(node : AlterTable) : String
      table = ident(node.table)
      action = node.action
      @query = if action.is_a?(DropConstraint)
                 @dialect.drop_constraint_statement(table, ident(validate_constraint_name!(action.name)), action.kind)
               else
                 @dialect.alter_table(table, action.accept(self))
               end
    end

    def visit(node : AddColumn) : String
      column = node.column
      @dialect.check_added_generated_column(column.stored?) if column.generated
      @dialect.add_column(column_definition(column), column.is_a?(CQL::PrimaryKey), current_time_default?(column))
    end

    # A column as declared in CREATE TABLE and ALTER TABLE ... ADD COLUMN: name, type, default and constraints.
    private def column_definition(column : CQL::BaseColumn, unique : Bool = column.unique?) : String
      default = database_time_default?(column) ? @dialect.current_timestamp(column.precision) : column.default
      # created_at/updated_at of any type keep taking the dialect's own current-time call, as they always did
      timestamp_column = time_column?(column) || column.name.in?(:created_at, :updated_at)
      definition = @dialect.define_column(ident(column), declared_type(column), default, column.null?, unique, timestamp_column)
      column.comment.try { |comment| @dialect.commented_column(definition, comment) } || definition
    end

    # The type as a definition writes it: with its collation, and with the expression of a generated column.
    private def declared_type(column : CQL::BaseColumn) : String
      type = collated_type(column)
      column.generated.try { |expression| "#{type} #{@dialect.generated_column(expression, column.stored?)}" } || type
    end

    private def collated_type(column : CQL::BaseColumn) : String
      column.collation.try { |collation| @dialect.collated_type(column.type, collation) } || column.type
    end

    # The portable spelling "CURRENT_TIMESTAMP" (any case) on a Time column is the database's current time.
    private def current_time_default?(column : CQL::BaseColumn) : Bool
      current_time?(column, column.default)
    end

    # Also the dialect's own call, which `Table#timestamps` declares: it follows the column's precision.
    private def database_time_default?(column : CQL::BaseColumn) : Bool
      current_time_default?(column) || (time_column?(column) && column.default == @dialect.current_timestamp)
    end

    private def current_time?(column : CQL::BaseColumn, value : DB::Any) : Bool
      time_column?(column) && value.is_a?(String) && value.compare("CURRENT_TIMESTAMP", case_insensitive: true).zero?
    end

    # `CQL::Date` is `Time`, so a date column is asked; it keeps its defaults quoted.
    private def time_column?(column : CQL::BaseColumn) : Bool
      column.is_a?(CQL::Column(Time)) && !column.date?
    end

    def visit(node : DropColumn) : String
      @dialect.drop_column(column_ident(node.column_name))
    end

    def visit(node : DropIndex) : String
      name, table = qualified_ident(node.index.index_name.to_s, "index name"), ident(node.index.table)
      node.concurrently? ? @dialect.drop_index_concurrently(name, table) : @dialect.drop_index(name, table)
    end

    def visit(node : RenameColumn) : String
      @dialect.rename_column(
        node.table_name,
        column_ident(node.old_name),
        column_ident(node.new_name),
        redefined_column_type(node.column),
      )
    end

    def visit(node : RenameTable) : String
      @dialect.rename_table(ident(node.table), ident(CQL::Identifier.validate!(node.new_name.to_s, "table name")))
    end

    def visit(node : ChangeColumn) : String
      @dialect.modify_column(
        node.table_name,
        column_ident(node.column.name),
        redefined_column_type(node.column),
      )
    end

    # What a column rename or type change hands the dialect after the column name. The definition leaves UNIQUE
    # out: restating it adds a second unique index.
    private def redefined_column_type(column : CQL::BaseColumn) : String
      name = "#{ident(column)} "
      definition = column_definition(column, unique: false)
      raise CQL::Error.new("Column definition #{definition} does not start with #{name}") unless definition.starts_with?(name)
      auto_increment = column.is_a?(CQL::PrimaryKey) && column.auto_increment?
      # A statement that changes only the type takes it bare: the expression of a generated column stays as it is.
      @dialect.column_redefinition(collated_type(column), definition.lchop(name), auto_increment)
    end

    def visit(node : AddForeignKey) : String
      # Format actions for SQL
      on_delete_sql = node.fk.on_delete.to_s.upcase.gsub("_", " ")
      on_update_sql = node.fk.on_update.to_s.upcase.gsub("_", " ")

      validate_foreign_key!(node.fk)
      @dialect.add_foreign_key(
        ident(CQL::Identifier.validate!(node.fk.constraint_name, "foreign key name")),
        ident(node.fk.table),
        node.fk.columns.map { |column| ident(column) },
        ident(node.fk.references_table),
        node.fk.references_columns.map { |column| ident(column) },
        on_delete_sql, # Use formatted SQL string
        on_update_sql  # Use formatted SQL string
      ) + deferrable(node.fk) + not_valid(node.validate?)
    end

    # The clause of a deferrable key, empty for one that is not.
    private def deferrable(fk : CQL::ForeignKey) : String
      fk.deferrable.try { |mode| @dialect.deferrable_constraint(mode) } || ""
    end

    # The clause of a constraint added without checking the rows the table holds.
    private def not_valid(validate : Bool) : String
      validate ? "" : @dialect.not_valid_constraint
    end

    # Foreign key parts that are spliced into DDL as identifiers.
    private def validate_foreign_key!(fk : CQL::ForeignKey) : Nil
      validate_optional!(fk.name, "foreign key name")
      return if @quote_identifiers
      fk.columns.each { |col| validate_column!(col) }
      CQL::Identifier.validate!(fk.references_table.to_s, "table name")
      fk.references_columns.each { |col| validate_column!(col) }
    end

    # A name the caller wrote, not one read off the schema: escaped by its quotes when quoting,
    # otherwise it has to be a plain identifier.
    private def column_ident(name) : String
      @quote_identifiers ? ident(name) : CQL::Identifier.validate!(name.to_s, "column name")
    end

    private def validate_column!(name) : Nil
      CQL::Identifier.validate!(name.to_s, "column name") unless @quote_identifiers
    end

    # `name` or `schema.name`, each part quoted on its own.
    private def qualified_ident(name : String, kind : String) : String
      CQL::Identifier.validate_qualified!(name, kind).split('.').join('.') { |part| ident(part) }
    end

    # PostgreSQL truncates longer names (and IF NOT EXISTS can then skip a different index); MySQL rejects them.
    private def validate_index_name!(name : String) : String
      CQL::Identifier.validate!(name, "index name")
      return name if name.size <= CQL::Index::MAX_NAME_LENGTH
      raise ArgumentError.new("Index name #{name.inspect} is longer than #{CQL::Index::MAX_NAME_LENGTH} characters; give the index a shorter name")
    end

    private def validate_optional!(name : String?, kind : String) : Nil
      CQL::Identifier.validate!(name, kind) if name
    end

    def visit(node : DropForeignKey) : String
      @dialect.drop_foreign_key(node.table, ident(CQL::Identifier.validate!(node.fk, "foreign key name")))
    end

    def visit(node : AddCheck) : String
      validate_constraint_name!(node.constraint.name)
      @dialect.add_constraint(@dialect.define_check_constraint(node.constraint, @quote_identifiers)) + not_valid(node.validate?)
    end

    def visit(node : AddExclusion) : String
      validate_constraint_name!(node.constraint.name)
      @dialect.add_constraint(@dialect.define_exclusion_constraint(node.constraint, @quote_identifiers))
    end

    def visit(node : ValidateConstraint) : String
      @dialect.validate_constraint(ident(validate_constraint_name!(node.name)))
    end

    def visit(node : AddUnique) : String
      validate_constraint_name!(node.constraint.name)
      node.constraint.columns.each { |column| validate_column!(column) }
      @dialect.add_constraint(@dialect.define_unique_constraint(node.constraint, @quote_identifiers))
    end

    # The ALTER TABLE action alone. `visit(AlterTable)` asks the dialect for the whole statement instead
    # (`drop_constraint_statement`), since CockroachDB drops a unique constraint with a statement of its own.
    def visit(node : DropConstraint) : String
      @dialect.drop_constraint(ident(validate_constraint_name!(node.name)), node.kind)
    end

    def visit(node : ChangeDefault) : String
      column = node.column
      expression = @dialect.current_timestamp(column.precision) if current_time_default?(column)
      @dialect.change_default(column_ident(column.name), column.default, expression)
    end

    def visit(node : ChangeNull) : String
      column = node.column
      @dialect.change_null(column_ident(column.name), column.null?) { redefined_column_type(column) }
    end

    def visit(node : FillNulls) : String
      expression = @dialect.current_timestamp if current_time?(node.column, node.value)
      @query = @dialect.fill_nulls(ident(node.table), column_ident(node.column.name), node.value, expression)
    end

    # Empty where the dialect has no comment statement: `AlterTable#statements` leaves those out.
    def visit(node : CommentOnColumn) : String
      @query = @dialect.comment_on_column(ident(node.table), column_ident(node.column.name), node.comment) || ""
    end

    # Empty on a dialect that keeps no comments, as for `CommentOnColumn`.
    def visit(node : ChangeComment) : String
      column = node.column
      @query = @dialect.change_column_comment(ident(node.table), column_ident(column.name), column.comment) do
        redefined_column_type(column)
      end || ""
    end

    def visit(node : CommentOnTable) : String
      @query = @dialect.comment_on_table(ident(node.table), node.comment) || ""
    end

    def visit(node : ChangeTableComment) : String
      @query = @dialect.change_table_comment(ident(node.table), node.comment) || ""
    end

    def visit(node : CreateView) : String
      name = qualified_ident(node.name, "view name")
      @query = if node.materialized?
                 @dialect.create_materialized_view(name, node.query, node.with_data?)
               else
                 @dialect.create_view(name, node.query, node.or_replace?)
               end
    end

    def visit(node : DropView) : String
      name = qualified_ident(node.name, "view name")
      @query = node.materialized? ? @dialect.drop_materialized_view(name) : @dialect.drop_view(name)
    end

    def visit(node : RefreshMaterializedView) : String
      @query = @dialect.refresh_materialized_view(qualified_ident(node.name, "view name"), node.concurrently?)
    end

    def visit(node : CreateEnum) : String
      @query = @dialect.create_enum(qualified_ident(node.name, "enum type name"), node.values)
    end

    def visit(node : DropEnum) : String
      @query = @dialect.drop_enum(qualified_ident(node.name, "enum type name"))
    end

    def visit(node : AddEnumValue) : String
      @query = @dialect.add_enum_value(qualified_ident(node.name, "enum type name"), node.value, node.before, node.after)
    end

    def visit(node : RenameEnumValue) : String
      @query = @dialect.rename_enum_value(qualified_ident(node.name, "enum type name"), node.from, node.to)
    end

    # The dialect quotes an extension's name itself: `uuid-ossp` is not a plain identifier.
    def visit(node : EnableExtension) : String
      @query = @dialect.enable_extension(node.name)
    end

    def visit(node : DisableExtension) : String
      @query = @dialect.disable_extension(node.name)
    end

    def visit(node : CreateNamespace) : String
      @query = @dialect.create_namespace(ident(CQL::Identifier.validate!(node.name, "schema name")))
    end

    def visit(node : DropNamespace) : String
      @query = @dialect.drop_namespace(ident(CQL::Identifier.validate!(node.name, "schema name")))
    end

    def visit(node : RenameIndex) : String
      @query = @dialect.rename_index(
        ident(node.table),
        qualified_ident(node.old_name, "index name"),
        ident(validate_index_name!(node.new_name)),
      )
    end

    # Constraint names share the limit of index names: PostgreSQL truncates longer ones, MySQL rejects them.
    private def validate_constraint_name!(name : String?) : String
      name = CQL::Identifier.validate!(name || raise(ArgumentError.new("A constraint changed by schema.alter needs a name")), "constraint name")
      return name if name.size <= CQL::Index::MAX_NAME_LENGTH
      raise ArgumentError.new("Constraint name #{name.inspect} is longer than #{CQL::Index::MAX_NAME_LENGTH} characters; give the constraint a shorter name")
    end
  end
end
