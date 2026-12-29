module CQL
  module ActiveRecord
    module Queryable
      # The QueryBuilder class provides a chainable interface for building queries
      # while maintaining type safety and integration with the CQL::Query system.
      class QueryBuilder(T)
        include Enumerable(T)
        include SqlMethods(T)

        @query : CQL::Query
        @model_class : T.class
        @preload_specs : Array(Array(Symbol)) = [] of Array(Symbol)
        # The records once read by `load` or a first iteration; chain calls build a new, unloaded builder.
        @records : Array(T)? = nil
        @pending_records : CQL::Promise(Array(T))? = nil
        # The owner's model and association name when this relation is a strict owner's association (see
        # `StrictLoading`): its first read is refused. Chain calls build a builder without it.
        @strict_reads : {String, String}? = nil

        # Initialize a new QueryBuilder with the given query
        # - **@param** query [CQL::Query] The underlying query object
        # - **@param** model_class [T.class] The model class
        def initialize(@query : CQL::Query, @model_class : T.class = T)
        end

        # Initialize with preload specs (used internally for cloning)
        protected def initialize(@query : CQL::Query, @model_class : T.class, @preload_specs : Array(Array(Symbol)))
        end

        # :nodoc:
        def rebind(schema : Schema) : self
          self.class.new(@query.rebind(schema), @model_class, @preload_specs.dup)
        end

        private def bind_record(record : T) : T
          record.with_binding(@query.schema.binding)
          strict = @query.strict_loading
          record = record.strict_loading!(strict) unless strict.nil?
          @query.readonly? ? record.readonly! : record
        end

        private def bind_record(record : U) : U forall U
          record
        end

        private def persistence_model
          BoundModel(T).new(@query.schema.binding)
        end

        # Get the model class
        def model_class : T.class
          @model_class
        end

        # Create a QueryBuilder for the given model type
        # - **@param** model_class [Class] The model class
        # - **@return** [QueryBuilder(T)] A new query builder instance
        def self.from_model(model_class : T.class) : QueryBuilder(T) forall T
          schema = model_class.schema
          table = model_class.table
          query = CQL::Query.new(schema).from(table)
          # A subclass of a single-table inheritance hierarchy reads the rows of its class and its subclasses
          if condition = model_class.cql_sti_condition
            query.where(condition)
          end
          new(query, model_class)
        end

        # Get the underlying CQL::Query object
        # - **@return** [CQL::Query] The query object
        def query
          @query
        end

        # Create a new QueryBuilder with a modified query using a block
        # - **@yield** [CQL::Query] The query to modify
        # - **@return** [QueryBuilder(T)] A new query builder instance
        def with_query(&block : CQL::Query -> CQL::Query)
          # Create a new query by applying the block to a copy of the current query
          new_query = block.call(@query.clone)
          self.class.new(new_query, @model_class, @preload_specs.dup)
        end

        # Clone the current QueryBuilder and apply modifications
        # - **@return** [QueryBuilder(T)] A new query builder instance
        protected def clone_builder : self
          self.class.new(@query.clone, @model_class, @preload_specs.dup)
        end

        # Add where conditions
        # - **@param** conditions [Hash] The conditions to filter by
        # - **@return** [QueryBuilder(T)] Self for chaining
        def where(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any)))
          clone_builder.tap(&.query.where(conditions))
        end

        # A raw SQL fragment with bound `?` / `:name` values (`sql` must be a literal).
        def where(__sql sql : String, *positional, **named)
          clone_builder.tap(&.query.where(sql, *positional, **named))
        end

        # Add where conditions with hash syntax
        # - **@param** fields [Hash] The conditions using hash syntax
        # - **@return** [QueryBuilder(T)] Self for chaining
        def where(**fields)
          ColumnCheck.keys!(T, fields)
          clone_builder.tap(&.query.where(**T.cql_normalized(fields)))
        end

        # Add where conditions with block
        # - **@yield** [FilterBuilder] The block to build conditions
        # - **@return** [QueryBuilder(T)] Self for chaining
        def where(&) : self
          columns = T.cql_columns
          condition = with columns yield columns
          clone_builder.tap(&.query.where(condition))
        end

        # Order by typed columns; unknown column names are compile-time errors.
        #
        # ```
        # User.query.order_by(created_at: :desc, name: :asc)
        # ```
        def order_by(**fields : **N) : self forall N
          {%
            # `T::Columns` is not found through a model that has subclasses: see `ColumnCheck.associations!`
            model = T.superclass.subclasses.find { |type| type.stringify == T.stringify }
            raise "CQL: cannot find the class #{T} names among #{T.superclass}'s subclasses" unless model
            columns = ([model] + model.ancestors).find(&.constant(:Columns)).constant(:Columns).resolve
            N.keys.each do |key|
              unless columns.has_method?(key.stringify)
                raise "CQL order_by: #{T} has no column `#{key}`. Columns: #{columns.methods.map(&.name).reject { |name| name == "initialize" }.join(", ").id}"
              end
            end
          %}
          clone_builder.tap do |builder|
            fields.each { |name, direction| builder.query.order_by[T.cql_column(name)] = Expression::Ordering.parse(direction.to_s) }
          end
        end

        # Orders by the position of *column*'s value in *values* (`CASE column WHEN ? THEN 0 ... END`), after any
        # order already given on other columns (an order on *column* itself is replaced, as `order_by` replaces
        # one), and keeps only rows holding one of them unless *filter* is false (rows holding none come last
        # then). No values adds a condition that matches nothing (or changes nothing without the filter). A `nil`
        # value never matches; with joins, name the column as `"table.column"` if it is ambiguous.
        #
        # ```
        # Post.in_order_of(:status, ["live", "review", "draft"])
        # ```
        def in_order_of(column : Symbol | String, values : Array, filter : Bool = true) : self
          return clone_builder.tap { |builder| builder.query.where("1 = 0") if filter } if values.empty?
          ordered = clone_builder.tap(&.query.in_order_of(column, values))
          return ordered unless filter
          ordered.where({column => values.map(&.as(DB::Any)) - [nil]} of String | Symbol => DB::Any | Array(DB::Any))
        end

        # Joins an association declared on the model (`has_one`, `has_many`, `belongs_to`).
        # The optional block adds typed conditions to the join, written against the
        # model's columns and its associations (`profile.country == "US"`).
        #
        # Joins associations of associations: `Author.joins(posts: :comments)` joins the author's posts, then
        # those posts' comments. A value is an association, an array of them, or a named tuple for deeper levels
        # (`joins(:profile, posts: [:tags, {comments: :votes}])`); a step shared by several paths of one call is
        # joined once. Each table may appear once in a query: a path reaching a table already joined, by this call
        # or an earlier one (`joins(:posts).joins(posts: :comments)`), raises `ArgumentError`.
        #
        # A literal name and the keys of *nested* are checked when the program compiles (`joins(:profilez)` does not
        # compile); the names below the keys when the call runs. A name known only at run time is given as a String
        # (`joins(name.to_s)`) and checked when the call runs.
        def joins(**nested) : self
          ColumnCheck.associations!(T, nested)
          join_paths([] of Symbol, nested, Expression::JoinType::INNER)
        end

        # :ditto:
        def left_joins(**nested) : self
          ColumnCheck.associations!(T, nested)
          join_paths([] of Symbol, nested, Expression::JoinType::LEFT)
        end

        {% for kind in %w[T::Association String] %}
          # :ditto:
          def joins(association : {{ kind.id }}, &) : self
            columns = T.cql_columns
            join_association(T.cql_association_name(association), Expression::JoinType::INNER, with columns yield columns)
          end

          # :ditto:
          def left_joins(association : {{ kind.id }}, &) : self
            columns = T.cql_columns
            join_association(T.cql_association_name(association), Expression::JoinType::LEFT, with columns yield columns)
          end

          # :ditto:
          def joins(association : {{ kind.id }}, **nested) : self
            ColumnCheck.associations!(T, nested)
            join_paths([T.cql_association_name(association)], nested, Expression::JoinType::INNER)
          end

          # :ditto:
          def joins(association : {{ kind.id }}, *associations : {{ kind.id }}, **nested) : self
            ColumnCheck.associations!(T, nested)
            join_paths(association_names(association, associations), nested, Expression::JoinType::INNER)
          end

          # :ditto:
          def left_joins(association : {{ kind.id }}, **nested) : self
            ColumnCheck.associations!(T, nested)
            join_paths([T.cql_association_name(association)], nested, Expression::JoinType::LEFT)
          end

          # :ditto:
          def left_joins(association : {{ kind.id }}, *associations : {{ kind.id }}, **nested) : self
            ColumnCheck.associations!(T, nested)
            join_paths(association_names(association, associations), nested, Expression::JoinType::LEFT)
          end
        {% end %}

        private def association_names(first, rest) : Array(Symbol)
          names = [T.cql_association_name(first)]
          rest.each { |name| names << T.cql_association_name(name) }
          names
        end

        private def join_paths(associations : Array(Symbol), nested, type : Expression::JoinType) : self
          paths = associations.map { |association| [association] }
          collect_join_paths(nested, [] of Symbol, paths)
          raise ArgumentError.new("joins needs at least one association") if paths.empty?
          joined = Set(Array(Symbol)).new
          clone_builder.tap do |builder|
            paths.each do |path|
              steps = T.cql_association_path(path)
              names = T.cql_association_name_path(path)
              steps.each_with_index do |(table, _key, on), index|
                # A step is the chain of association names that reaches it (a through name stands for two)
                next unless joined.add?(names[0..index])
                builder.query.join_on(table, type) { |join| on.call(join) }
              end
            end
          end
        end

        private def collect_join_paths(step : Symbol, prefix : Array(Symbol), paths : Array(Array(Symbol))) : Nil
          paths << prefix + [step]
        end

        private def collect_join_paths(steps : Array | Tuple, prefix : Array(Symbol), paths : Array(Array(Symbol))) : Nil
          steps.each { |step| collect_join_paths(step, prefix, paths) }
        end

        private def collect_join_paths(steps : NamedTuple, prefix : Array(Symbol), paths : Array(Array(Symbol))) : Nil
          steps.each { |name, rest| collect_join_paths(rest, prefix + [name], paths) }
        end

        private def join_association(association : Symbol, type : Expression::JoinType, extra : Expression::ConditionBuilder? = nil) : self
          table, _key, on = T.cql_association(association)
          clone_builder.tap do |builder|
            builder.query.join_on(table, type) do |join|
              condition = on.call(join)
              extra ? condition & extra : condition
            end
          end
        end

        # Add LIKE conditions
        # - **@param** field [Symbol | String] The field to match
        # - **@param** pattern [String] The LIKE pattern
        # - **@return** [QueryBuilder(T)] Self for chaining
        @[Deprecated("Use `where { name.like(\"%a%\") }`")]
        def where_like(field : Symbol | String, pattern : String)
          clone_builder.tap(&.query.where_like(field, pattern))
        end

        # Add greater-than condition
        # Useful for cursor-based pagination and range queries.
        # - **@param** field [Symbol | String] The field to compare
        # - **@param** value [DB::Any] The value to compare against
        # - **@return** [QueryBuilder(T)] Self for chaining
        @[Deprecated("Use `where { age > 5 }`")]
        def where_gt(field : Symbol | String, value : DB::Any)
          clone_builder.tap(&.query.where_gt(field, value))
        end

        # Add less-than condition
        # Useful for cursor-based pagination and range queries.
        # - **@param** field [Symbol | String] The field to compare
        # - **@param** value [DB::Any] The value to compare against
        # - **@return** [QueryBuilder(T)] Self for chaining
        @[Deprecated("Use `where { age < 5 }`, or `where(age: ...5)`")]
        def where_lt(field : Symbol | String, value : DB::Any)
          clone_builder.tap(&.query.where_lt(field, value))
        end

        # Add order by clauses
        # - **@param** fields [Symbol*] The fields to order by
        # - **@return** [QueryBuilder(T)] Self for chaining
        def order(*fields : Symbol | String)
          clone_builder.tap(&.query.order(*fields))
        end

        # Add order by clauses with hash syntax
        # - **@param** fields [Hash] The fields and directions to order by
        # - **@return** [QueryBuilder(T)] Self for chaining
        def order(**fields)
          clone_builder.tap(&.query.order(**fields))
        end

        # Set limit for the query
        # - **@param** value [Int32] The limit value
        # - **@return** [QueryBuilder(T)] Self for chaining
        def limit(value : Int32)
          clone_builder.tap(&.query.limit(value))
        end

        # Set offset for the query
        # - **@param** value [Int32] The offset value
        # - **@return** [QueryBuilder(T)] Self for chaining
        def offset(value : Int32)
          clone_builder.tap(&.query.offset(value))
        end

        # Add group by clauses
        # - **@param** columns [Symbol*] The columns to group by
        # - **@return** [QueryBuilder(T)] Self for chaining
        def group(*columns : Symbol | String)
          clone_builder.tap(&.query.group(*columns))
        end

        # Add having conditions
        # - **@yield** [HavingBuilder] The block to build having conditions
        # - **@return** [QueryBuilder(T)] Self for chaining
        #
        # The block may use implicit self (`having { count(:id) > 1 }`) or take
        # the builder (`having { |h| h.count(:id) > 1 }`).
        def having(&)
          builder = clone_builder
          having_builder = builder.query.having_builder
          condition = with having_builder yield having_builder
          builder.query.having = Expression::Having.new(condition.condition)
          builder
        end

        # Set distinct flag
        # - **@return** [QueryBuilder(T)] Self for chaining
        def distinct
          clone_builder.tap(&.query.distinct)
        end

        # Execute automatic left join
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@return** [QueryBuilder(T)] Self for chaining
        def left(table_or_alias : Symbol)
          clone_builder.tap(&.query.left(table_or_alias))
        end

        # Execute automatic right join
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@return** [QueryBuilder(T)] Self for chaining
        def right(table_or_alias : Symbol)
          clone_builder.tap(&.query.right(table_or_alias))
        end

        # Execute left join with block conditions
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@yield** [FilterBuilder] The block to build join conditions
        # - **@return** [QueryBuilder(T)] Self for chaining
        def left(table_or_alias : Symbol, &block : Expression::FilterBuilder -> Expression::ConditionBuilder)
          builder = clone_builder
          builder.query.left(table_or_alias, &block)
          builder
        end

        # Execute right join with block conditions
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@yield** [FilterBuilder] The block to build join conditions
        # - **@return** [QueryBuilder(T)] Self for chaining
        def right(table_or_alias : Symbol, &block : Expression::FilterBuilder -> Expression::ConditionBuilder)
          builder = clone_builder
          builder.query.right(table_or_alias, &block)
          builder
        end

        # Execute automatic left join using named arguments for table aliasing
        # - **@param** tables_with_aliases [NamedTuple] Table name => alias
        # - **@return** [QueryBuilder(T)] Self for chaining
        def left(**tables_with_aliases)
          clone_builder.tap(&.query.left(**tables_with_aliases))
        end

        # Execute automatic right join using named arguments for table aliasing
        # - **@param** tables_with_aliases [NamedTuple] Table name => alias
        # - **@return** [QueryBuilder(T)] Self for chaining
        def right(**tables_with_aliases)
          clone_builder.tap(&.query.right(**tables_with_aliases))
        end

        # The `CQL::Query` that `count` runs, on the same executor as this query.
        def count_query(column : Symbol = :*) : CQL::Query
          count_query_for(aggregate_query, column)
        end

        # The query an aggregate reads: a row lock is dropped, since PostgreSQL refuses `FOR UPDATE` beside an
        # aggregate and a count or existence check has no rows to hold.
        private def aggregate_query : CQL::Query
          @query.clone.unscope(:lock)
        end

        private def read_count(query : CQL::Query) : Int64 | Int32
          query.get(Int64 | Int32 | Nil) || 0_i64
        end

        private def count_query_for(query : CQL::Query, column : Symbol) : CQL::Query
          windowed = !query.limit.nil? || !query.offset.nil?
          if column == :* && !query.eager_loads.empty? && !query.group_by? && !query.having && (key = primary_key_column(query))
            return distinct_count(query, key)
          end
          query.unscope(:order) if column == :* || !windowed
          return query.count(column) unless windowed

          counted = CQL::Query.new(query.schema)
          comments_to_outer(query, counted)
          counted.from(select_for_count(query, column), as: :counted_rows)
            .count(column)
            .pinned_like(query)
        end

        # A windowed count's comments and hints go on the outer statement, where MySQL reads hints and a log
        # shows the tag at the end.
        private def comments_to_outer(inner : CQL::Query, outer : CQL::Query) : Nil
          outer.annotation_texts.concat(inner.annotation_texts) if inner.annotation_texts?
          outer.optimizer_hint_texts.concat(inner.optimizer_hint_texts) if inner.optimizer_hint_texts?
          inner.unscope(:annotate, :optimizer_hints)
        end

        # The records an eager load joins, each counted once however many rows its `has_many` joins make. A limit
        # and an offset apply after `DISTINCT`, so they window records; the order does not change a count.
        private def distinct_count(query : CQL::Query, key : String) : CQL::Query
          query.unscope(:order, :select)
          query.select(key).distinct = true
          counted = CQL::Query.new(query.schema)
          comments_to_outer(query, counted)
          counted.from(query, as: :counted_rows).count(:*).pinned_like(query)
        end

        # Narrows an implicit `SELECT *` to the columns the outer count needs.
        private def select_for_count(query : CQL::Query, column : Symbol) : CQL::Query
          explicit = !query.columns.empty? || query.select_expressions?
          return query if explicit || query.distinct? || query.distinct_on?
          return query.select(column) unless column == :*

          query.group_by? ? select_group_columns(query) : select_primary_key(query)
        end

        private def select_group_columns(query : CQL::Query) : CQL::Query
          query.tap { |grouped| grouped.columns.concat(grouped.group_by) }
        end

        private def select_primary_key(query : CQL::Query) : CQL::Query
          primary_key_column(query).try { |column| query.select(column) } || query
        end

        private def primary_key_column(query : CQL::Query) : String?
          table_alias, info = query.query_tables.first
          info[:table].primary_key.try { |primary_key| "#{table_alias}.#{primary_key.name}" }
        end

        # Whether the query returns at least *rows* rows, reading no more than that:
        # stepping over an unshaped query's primary key rows (under the relation's lock, so `lock.exists?` reads
        # the current row), or counting the capped window (without it: PostgreSQL refuses a lock beside COUNT).
        private def returns_at_least?(rows : Int32) : Bool
          query = @query.clone.unscope(:order).limit(capped_limit(rows))
          column = primary_key_column(query) unless shapes_rows?(query)
          return read_count(count_query_for(query.unscope(:lock), :*)) >= rows unless column
          query.select(column).returns_rows?(rows)
        end

        # The query's own limit when it is tighter than *rows*; a negative limit means none.
        private def capped_limit(rows : Int32) : Int32
          limit = @query.limit
          limit && limit >= 0 ? Math.min(limit, rows) : rows
        end

        # An explicit select, DISTINCT or grouping decides which rows come back.
        private def shapes_rows?(query : CQL::Query) : Bool
          selected = !query.columns.empty? || query.select_expressions?
          deduplicated = query.distinct? || query.distinct_on?
          selected || deduplicated || query.group_by? || !query.having.nil?
        end

        # Add avg aggregate
        # - **@param** column [Symbol] The column to average
        # - **@return** [Float64] The average result
        def avg(column : Symbol)
          result = aggregate_query.avg(column).plain_aggregates
          result = result.get(Float64 | Int64 | Int32 | Nil) if result.responds_to?(:get)
          result || 0.0
        end

        {% for aggregate in %w[sum avg min max] %}
          # The {{aggregate.id}} read as *kind*, nil when it is NULL (no rows): `{{aggregate.id}}(:price, as: BigDecimal)`
          # for a decimal column, whose aggregate does not fit the numbers the plain form reads.
          def {{aggregate.id}}(column : Symbol, as kind : U.class) : U? forall U
            query = aggregate_query.{{aggregate.id}}(column)
            query.plain_aggregates if plain_number?(kind)
            query.get(as: Union(U, Nil))
          end
        {% end %}

        # Whether *kind* holds nothing but integers and floats, so an aggregate read as it must not be a decimal.
        private def plain_number?(kind : U.class) : Bool forall U
          {{ U.union_types.all? { |type| type == Nil || type < Int || type < Float } }}
        end

        # Merge with another QueryBuilder; the result preloads what either does
        # - **@param** other [QueryBuilder(T)] The other query builder to merge
        # - **@return** [QueryBuilder(T)] A new merged query builder
        def merge(other : QueryBuilder(T))
          unless @query.schema.binding == other.query.schema.binding
            raise CQL::Error.new("Cannot merge queries with different bindings")
          end
          merged_query = @query.clone.merge(other.query)
          self.class.new(merged_query, @model_class, (@preload_specs + other.@preload_specs).uniq)
        end

        # Add associations to preload (eager load) to avoid N+1 queries.
        # Preloaded associations are fetched in separate batch queries after
        # the main query executes, then injected into the parent records.
        # - **@param** associations [Symbol*] The association names to preload
        # - **@return** [QueryBuilder(T)] A new query builder with preload configured
        #
        # **Example**
        # ```
        # User.preload(:posts).all                     # Preload an association
        # User.where(active: true).preload(:posts).all # Chain with where
        # ```
        #
        # Nested associations are named as in `joins`: `preload(posts: :comments)` preloads the posts, then their
        # comments; `preload(:author, posts: [:comments, {tags: :owner}])` several at each level. Each level runs
        # its own queries, on the records the level above read.
        #
        # A literal name and the keys of *nested* are checked when the program compiles; a String and the names below
        # the keys when the call runs, before any query. A declared association that cannot be preloaded
        # (`cache: false`) is skipped; nothing can be preloaded below one, below a polymorphic `belongs_to`, or below
        # an association of struct records (`ArgumentError`).
        def preload(**nested) : self
          ColumnCheck.associations!(T, nested)
          preloading([] of Symbol, nested)
        end

        {% for kind in %w[T::Association String] %}
          # :ditto:
          def preload(association : {{ kind.id }}, **nested) : self
            ColumnCheck.associations!(T, nested)
            preloading([T.cql_association_name(association)], nested)
          end

          # :ditto:
          def preload(association : {{ kind.id }}, *associations : {{ kind.id }}, **nested) : self
            ColumnCheck.associations!(T, nested)
            preloading(association_names(association, associations), nested)
          end
        {% end %}

        private def preloading(associations : Array(Symbol), nested) : self
          paths = associations.map { |association| [association] }
          collect_join_paths(nested, [] of Symbol, paths)
          raise ArgumentError.new("preload needs at least one association") if paths.empty?
          checked = paths.map { |path| T.cql_preload_path(path) }
          clone_builder.tap do |builder|
            checked.each { |path| builder.@preload_specs << path unless builder.@preload_specs.includes?(path) }
          end
        end

        # Reads the associations with the records, in the same query: `Author.eager_load(:posts, :profile)` joins
        # each one with a `LEFT OUTER JOIN` and builds the authors, their posts and their profiles from its rows, so
        # reading them later runs no query. A condition on a joined table also decides which associated records are
        # loaded: `Author.eager_load(:posts).where { posts.published == true }` reads the authors with a published
        # post, each with only those posts.
        #
        # Only `belongs_to`, `has_one` and `has_many` associations that cache their records are joined (`preload` the
        # others), each table once per query (an `ArgumentError` names a table already in the query), one level
        # deep. With a `has_many`, a limit or an offset (`limit`, `first`, `last`, `find`) counts records: one query
        # reads the keys of the records in the window and a second reads them with their associations. `count`
        # counts records; other aggregates see the joined rows. `select` may name owner columns (the primary key is
        # always read), but no aliases, aggregates or window functions.
        {% for kind in %w[T::Association String] %}
          def eager_load(association : {{ kind.id }}) : self
            eager_loading([T.cql_association_name(association)])
          end

          # :ditto:
          def eager_load(association : {{ kind.id }}, *associations : {{ kind.id }}) : self
            eager_loading(association_names(association, associations))
          end
        {% end %}

        private def eager_loading(names : Array(Symbol)) : self
          clone_builder.tap do |builder|
            names.each do |name|
              next if builder.query.eager_loads.includes?(name)
              scoped = T.cql_eager_step(name).target_condition.try { |condition| Expression::ConditionBuilder.new(condition) }
              table, _key, on = T.cql_association(name)
              if builder.query.query_tables.has_key?(table.to_s)
                raise ArgumentError.new("#{T}.eager_load(#{name.inspect}) joins #{table}, which is already in the query " \
                                        "(the model's own table, a join or another eager load): preload(#{name.inspect}) instead")
              end
              builder.query.join_on(table, Expression::JoinType::LEFT) do |join|
                condition = on.call(join)
                scoped ? condition & scoped : condition
              end
              builder.query.eager_loads << name
              builder.query.eager_tables << table.to_s
            end
          end
        end

        # The row layout is the owner's and each association's columns, by position: an aliased column, an aggregate
        # or a window function would shift it.
        private def refuse_eager_select_expressions : Nil
          return unless @query.select_expressions?
          raise ArgumentError.new("eager_load reads #{T} and its associations by column position, so it cannot be " \
                                  "combined with aliased columns, aggregates or window functions in select: preload instead")
        end

        # A limit or an offset counts records, not the rows a `has_many` join multiplies: one query reads the keys of
        # the records in the window, in the relation's order, and another reads those records with their eager loads.
        private def windowed_eager_records : Array(T)
          keys = window_keys
          unlimited = unscope(:limit).unscope(:offset)
          found = {} of String => T
          CQL::ActiveRecord::IdChunks.each(keys, Math.max(1, @query.schema.adapter.dialect.max_bind_params - @query.to_sql[1].size - 1)) do |chunk|
            unlimited.where_primary_key(chunk).read_records.each { |record| found[record._cql_key.to_s] = record }
          end
          keys.compact_map { |key| found[key.to_s]? }
        end

        # The keys of the owners in the relation's window, each once, in order of their first row; it stops reading
        # once it has them.
        private def window_keys : Array(DB::Any)
          skip, wanted = @query.offset || 0, @query.limit
          return [] of DB::Any if wanted == 0
          refuse_eager_select_expressions
          query = @query.clone.unscope(:limit, :offset)
          query.select_in_order([query.schema.fetch_table(T.table).primary_key.not_nil!])
          seen = Set(String).new
          keys = [] of DB::Any
          query.each_row_while do |rows|
            key = CQL::ActiveRecord::IdChunks.bound(rows.read)
            keys << key if seen.add?(key.to_s) && seen.size > skip
            wanted.nil? || keys.size < wanted
          end
          keys
        end

        # Appends *step*'s marker (the association's join column), the class marker when its model has single-table
        # inheritance, and its table's columns to *selected*; returns the names the target model reads.
        private def eager_columns(query : Query, step : EagerLoading::Step(T), selected : Array(EagerLoading::Selected)) : Array(String)
          table, key, _on = T.cql_association(step.name)
          target = query.schema.fetch_table(table)
          selected << target.fetch_column(key)
          names = [] of String
          if column = step.inheritance_column
            selected << {target.fetch_column(column), :cql_sti_type}
            names << SingleTableInheritance::MARKER
          end
          columns = target.columns.values
          selected.concat(columns)
          names.concat(columns.map(&.name.to_s))
        end

        # Execute the query and return all results
        # When preloads are configured, automatically applies them to the results.
        # - **@return** [Array(T)] Array of model instances
        def all
          records = read_records
          apply_preloads(records) if @preload_specs.any?
          records
        end

        # The records of this relation, bound, with their eager loads attached and nothing preloaded.
        protected def read_records : Array(T)
          return eager_records unless @query.eager_loads.empty?
          # `Executable#all` has bound each record; `bind_record` also applies strict loading and read-only.
          classed(row_query(T)).all(T).map! { |record| bind_record(record) }
        end

        # *query*, reading first the column that names each row's class when `T` has single-table inheritance (see
        # `SingleTableInheritance::MARKER`). A query that selects aggregates or expressions is left as it is, and so is
        # one that picks its own columns and groups or is DISTINCT (another selected column would change which rows it
        # returns): their rows build `T` itself. A whole row already holds the column, so the marker changes nothing.
        private def classed(query : Query) : Query
          column = T.inheritance_column
          return query if column.nil? || query.select_expressions?
          reshaped = query.group_by? || query.having || query.distinct? || query.distinct_on?
          return query if reshaped && !@query.columns.empty?
          table = query.schema.fetch_table(T.table, model: T.name)
          query.clone.tap do |classed|
            columns = classed.columns.empty? ? table.columns.values : classed.columns.dup
            classed.select_in_order([{table.fetch_column(column), :cql_sti_type}] + columns.map(&.as(CQL::BaseColumn | {CQL::BaseColumn, Symbol})))
          end
        end

        # One query: the owner's columns, then each eager load's marker and columns (see `EagerLoading`).
        private def eager_records : Array(T)
          steps = @query.eager_loads.map { |name| T.cql_eager_step(name).as(EagerLoading::Step(T)) }
          return windowed_eager_records if (@query.limit || @query.offset) && steps.any?(&.collection?)
          refuse_eager_select_expressions
          query = @query.columns.empty? ? row_query(T) : @query.clone
          owner_columns = query.columns.dup
          owner_key = query.schema.fetch_table(T.table).primary_key
          owner_columns.unshift(owner_key) if owner_key && owner_columns.none?(&.same?(owner_key))
          selected = owner_columns.map(&.as(EagerLoading::Selected))
          owner_names = owner_columns.map(&.name.to_s)
          if column = T.inheritance_column
            selected.unshift({query.schema.fetch_table(T.table).fetch_column(column), :cql_sti_type})
            owner_names.unshift(SingleTableInheritance::MARKER)
          end
          target_names = steps.map { |step| eager_columns(query, step, selected).as(Array(String)) }
          query.select_in_order(selected)
          strict = @query.strict_loading.nil? ? T.strict_loading_by_default? : @query.strict_loading == true
          binding = @query.schema.binding
          owners = {} of String => T
          query.each_row do |rows|
            owner = T.new(EagerLoading::SlicedResultSet.new(rows, 0, owner_names))
            key = owner._cql_key.try(&.to_s) || "row:#{owners.size}"
            owners[key] ||= bind_record(owner)
            offset = owner_names.size
            steps.each_with_index do |step, index|
              step.read(rows, offset, target_names[index], key, binding, strict)
              offset += target_names[index].size + 1
            end
          end
          owners.map do |key, owner|
            steps.each { |step| owner = step.attach(owner, key) }
            owner
          end
        end

        # Runs this query on an explicit connection (see `Schema#with_connection`).
        def using(connection : DB::Connection) : self
          rebind(@query.schema.bind(connection))
        end

        # Runs this query on another executor, e.g. a `CQL::Postgres::AsyncEngine`.
        def using(transaction : DB::Transaction) : self
          rebind(@query.schema.bind(transaction))
        end

        def using(schema : CQL::Schema) : self
          if binding = schema.binding
            rebind(@query.schema.bind(binding))
          else
            rebind(@query.schema.bind(CQL::Binding.new(schema)))
          end
        end

        def using(executor : CQL::Executor) : self
          rebind(@query.schema.bind(CQL::Binding.new(executor)))
        end

        # The records, read once and kept on this builder: later iteration (`each`, `map`, `select { }` and every
        # other `Enumerable` method) uses them without a query. Without a block a method keeps its SQL meaning
        # (`count`, `sum(:col)`, `find(id)`, `select(:col)`); with a block it works on the loaded records.
        # `all` always runs the query. `find_each` streams in batches and keeps nothing.
        def to_a : Array(T)
          loaded_records.dup
        end

        # Reads the records now, if not read yet, and returns this builder.
        def load : self
          loaded_records
          self
        end

        # :nodoc:
        # Takes *records* as this relation's read records (preloading).
        def _inject_loaded(records : Array(T)) : self
          @records = records
          self
        end

        # Whether the records were read (by `load`, `to_a` or an iteration).
        def loaded? : Bool
          !memo.nil?
        end

        # Forgets the records read and reads them again (an explicit read: a strict owner's association allows it).
        def reload : self
          @pending_records = nil
          @records = all
          self
        end

        private def loaded_records : Array(T)
          @records ||= begin
            if pending = @pending_records
              pending.await.tap { @pending_records = nil } # a failed load raises again on the next read
            else
              @strict_reads.try { |model, association| StrictLoading.violation(model, association) }
              all
            end
          end
        end

        # Starts reading the records on another fiber (`CQL::Promise`) and returns this builder: the first `to_a`,
        # iteration or other read waits for them, or raises what the read raised. Inside a transaction they are read
        # now. Does nothing once the records are read or being read. Like the records it keeps, the pending read
        # belongs to one fiber's relation: do not share a relation between fibers.
        def load_async : self
          return self if @records || @pending_records
          @strict_reads.try { |model, association| StrictLoading.violation(model, association) }
          @pending_records = async { all.as(Array(T)) } # the block types self as QueryBuilder+, all as either row type
          self
        end

        # `count`, read on another fiber: a `CQL::Promise(Int64)`.
        def count_async(column : Symbol = :*)
          async { count(column) }
        end

        # `sum`, `minimum`, `maximum` and `average`, read on another fiber.
        def sum_async(column : Symbol)
          async { sum(column) }
        end

        # :ditto:
        def minimum_async(column : Symbol)
          async { minimum(column) }
        end

        # :ditto:
        def maximum_async(column : Symbol)
          async { maximum(column) }
        end

        # :ditto:
        def average_async(column : Symbol)
          async { average(column) }
        end

        # `pluck`, read on another fiber.
        def pluck_async(*columns : Symbol, as as_kind = DB::Any)
          async { pluck(*columns, as: as_kind) }
        end

        # `pluck { }`, read on another fiber; the block runs now, to name the columns.
        def pluck_async(&)
          columns = T.cql_columns
          selected = with columns yield columns
          async { plucked(selected) }
        end

        # `ids` and `exists?`, read on another fiber.
        def ids_async(as as_kind = Int64)
          async { ids(as: as_kind) }
        end

        # :ditto:
        def exists_async
          async { exists? }
        end

        # A promise for the block: on another fiber, or now when this fiber has a transaction open on the relation's
        # schema (another connection would not see its rows) or the schema is bound to one connection (two fibers
        # cannot share it). A fiber that must read from the primary to see its own writes (`RoutedSource`
        # *sticky_for*) passes that on.
        private def async(&block : -> V) : CQL::Promise(V) forall V
          schema = @query.schema
          return CQL.async(inline: true, &block) if schema.in_transaction? || schema.source.lends_one_connection?
          if role = schema.source.sticky_role
            prevent = CQL.preventing_writes?
            CQL.async { CQL.connected_to(role: role, prevent_writes: prevent) { block.call } }
          else
            CQL.async(&block)
          end
        end

        # :nodoc:
        def _strict_reads=(@strict_reads : {String, String}?) : {String, String}?
        end

        # The records read, of either builder's row type, for the methods that answer from them when loaded.
        private def memo
          @records
        end

        # The first *n* records: the loaded ones, else a query with `LIMIT n` (or the relation's own, if smaller).
        def first(n : Int) : Array(T)
          if records = @records
            return records.first(n)
          end
          limited_to(n).all
        end

        # The first record or nil, by `LIMIT 1` unless the records are loaded.
        def first? : T?
          if records = @records
            return records.first?
          end
          first
        end

        protected def limited_to(n : Int) : self
          raise ArgumentError.new("first(n) needs a non-negative n, got #{n}") if n < 0
          limit(capped_limit(n.to_i32))
        end

        # Whether a record with *record*'s primary key is among the selected rows: an `EXISTS` on that key,
        # unless the records are loaded or a limit, offset or grouping decides which rows there are.
        def includes?(record : T) : Bool
          key = record._cql_key
          return false if key.nil?
          return where_primary_key(key).exists? unless memo || windowed?
          loaded_records.any? { |loaded| loaded._cql_key == key }
        end

        # A limit, offset or row-shaping clause: adding a condition would change which rows it keeps.
        private def windowed? : Bool
          !@query.limit.nil? || !@query.offset.nil? || shapes_rows?(@query)
        end

        # Drops the loaded rows, after a statement that changed them.
        protected def forget_loaded : Nil
          @records = nil
          @pending_records = nil
        end

        # Execute the query and return all results as a custom type
        # Note: Preloading is not applied when using a custom type.
        # - **@param** as_kind [Class] The type to deserialize results as
        # - **@return** [Array] Array of instances of the specified type
        def all(as as_kind)
          marked_for(as_kind, row_query(as_kind)).all(as_kind).map { |record| bind_record(record) }
        end

        # Apply preloads to the fetched records
        private def apply_preloads(records : Array(T)) : Nil
          return if records.empty?

          T.cql_preload(records, @preload_specs)
        end

        # Execute the query and return the first result
        # - **@return** [T?] First model instance or nil
        def first(as as_kind = T)
          preloaded(first_row(as_kind))
        end

        private def first_row(kind : T.class) : T?
          return limited_to(1).read_records.first? unless @query.eager_loads.empty?
          bind_record(classed(row_query(kind)).first(kind))
        end

        private def first_row(kind)
          bind_record(row_query(kind).first(kind))
        end

        # Execute the query and return the first result, raises if not found
        # - **@return** [T] First model instance
        def first!(as as_kind = T)
          first(as_kind) || raise DB::NoResultsError.new("No records found")
        end

        # Execute the query and return the last result (using reverse order)
        # - **@return** [T?] Last model instance or nil
        def last(as as_kind = T)
          record = last_row(row_query(as_kind), as_kind)
          preloaded(record)
        end

        private def preloaded(record : T) : T
          return record unless @preload_specs.any?
          [record].tap { |records| apply_preloads(records) }.first
        end

        private def preloaded(record)
          record
        end

        # Execute the query and return the last result, raises if not found
        # - **@return** [T] Last model instance
        def last!(as as_kind = T)
          last(as_kind) || raise DB::NoResultsError.new("No records found")
        end

        # Execute the query and return a scalar value
        # - **@param** as [Type] The type to cast the result to
        # - **@return** [Type] The scalar result
        def get(as as_kind)
          bind_record(@query.get(as_kind))
        end

        # Yields each record, reading them first if not loaded yet (see `to_a`); `find_each` streams instead.
        def each(& : T ->)
          loaded_records.each { |record| yield record }
        end

        # Fetches one row with the order reversed; queries that reshape their rows
        # still load them all, since reordering them could change the result.
        private def last_row(query : Query, kind : T.class) : T?
          return plain_last_row(query, kind) if @query.eager_loads.empty?
          reversed = reversed_for_last(@query) unless reshapes_rows?(@query)
          return read_records.last? unless reversed
          QueryBuilder(T).new(reversed, @model_class, [] of Array(Symbol)).limited_to(1).read_records.first?
        end

        private def last_row(query : Query, kind)
          plain_last_row(query, kind)
        end

        private def marked_for(kind : T.class, query : Query) : Query
          classed(query)
        end

        private def marked_for(kind, query : Query) : Query
          query
        end

        private def plain_last_row(query : Query, kind)
          reversed = reversed_for_last(query) unless reshapes_rows?(query)
          bind_record(reversed ? marked_for(kind, reversed).first(kind) : marked_for(kind, query).all(kind).last?)
        end

        # Paging, grouping, aggregates and DISTINCT decide which rows exist, so the
        # reversed `ORDER BY ... LIMIT 1` would not pick the same last row.
        private def reshapes_rows?(query : Query) : Bool
          paged = query.limit || query.offset
          aggregated = query.group_by? || query.having || query.select_expressions?
          deduplicated = query.distinct? || query.distinct_on?
          !!(paged || aggregated || deduplicated)
        end

        # The reversed order, with the primary key DESC appended to break ties
        # (alone when the query is unordered); nil when neither exists.
        private def reversed_for_last(query : Query) : Query?
          keys = @query.schema.fetch_table(T.table, model: T.name).primary_key_columns
          return if keys.empty? && !query.order_by?
          reversed = query.clone.reverse_order
          keys.each { |key| reversed.order_by.put_if_absent(key, Expression::Ordering.desc) }
          reversed
        end

        # With joins and no explicit select, rows are hydrated from the model's own
        # columns only; aggregates and `pluck` keep the query untouched.
        private def row_query(kind) : Query
          joined_without_select = @query.columns.empty? && @query.joins?
          return @query unless joined_without_select && kind == T
          @query.clone.tap(&.columns.concat(@query.schema.fetch_table(T.table, model: T.name).columns.values))
        end

        # Check if any records exist
        # - **@return** [Bool] True if records exist
        def exists? : Bool
          returns_at_least?(1)
        end

        def exists?(**conditions)
          ColumnCheck.keys!(T, conditions)
          where(**conditions).exists?
        end

        # Convert to SQL string for debugging
        # - **@return** [String] The SQL query string
        def to_sql
          @query.to_sql.first
        end

        # The SQL and parameters as *generator*'s dialect writes them:
        # `User.where(active: true).to_sql(Expression::Generator.new(CQL::Adapter::Postgres))`.
        def to_sql(generator : Expression::Generator) : {String, Array(DB::Any)}
          @query.to_sql(generator)
        end

        # Get the SQL query and parameters
        # - **@return** [Tuple(String, Array)] The SQL query and parameters
        def to_sql_with_params
          @query.to_sql
        end

        # Additional QueryBuilder methods needed for full Active Record compatibility

        # Rows whose primary key (`T.primary_key_column`) is *key*. A UUID is bound as text.
        def where_primary_key(key : DB::Any | UUID) : QueryBuilder(T)
          clone_builder.tap(&.query.where(primary_key_expression == bindable_key(key)))
        end

        # The row whose composite key (`T.primary_key_columns`) is *key*: one equality per column.
        def where_primary_key(key : Tuple) : QueryBuilder(T)
          clone_builder.tap(&.query.where(composite_key_condition(key)))
        end

        # Rows whose primary key is any of *keys* (tuples for a composite key); none for an empty array.
        def where_primary_key(keys : Array) : QueryBuilder(T)
          return none if keys.empty?
          {% if T.has_method?(:_cql_composite_key) %}
            conditions = keys.map do |key|
              raise ArgumentError.new("#{T} has a composite primary key: give each key as a tuple, got #{key.inspect}") unless key.is_a?(Tuple)
              composite_key_condition(key).as(Expression::ConditionBuilder)
            end
            condition = CQL::ActiveRecord::IdChunks.any_of(conditions)
            clone_builder.tap(&.query.where(condition))
          {% else %}
            bound = keys.map { |key| bindable_key(key).as(DB::Any) }
            clone_builder.tap(&.query.where(primary_key_expression.in(bound)))
          {% end %}
        end

        # Qualified by the model's table, the query's first: a joined table can have a column of that name.
        private def primary_key_expression : Expression::Column
          key_column_expression(T.primary_key_column)
        end

        private def key_column_expression(key : Symbol) : Expression::Column
          @query.column_expression(@query.query_tables.first_key?.try { |table| "#{table}.#{key}" } || key)
        end

        # `a = ? AND b = ?` over the key's columns, *key*'s values bound in order.
        private def composite_key_condition(key : Tuple) : Expression::ConditionBuilder
          columns = T.primary_key_columns
          unless key.size == columns.size
            raise ArgumentError.new("#{T} has a #{columns.size}-column primary key (#{columns.join(", ")}), got #{key.size} values")
          end
          conditions = key.to_a.map_with_index do |value, index|
            key_column_expression(columns[index]) == CQL::ActiveRecord::IdChunks.bound(value)
          end
          conditions.reduce { |all, one| all & one }
        end

        private def bindable_key(key : UUID) : String
          key.to_s
        end

        private def bindable_key(key : DB::Any) : DB::Any
          key
        end

        # Find record by attributes
        # - **@param** conditions [Hash] The conditions to search by
        # - **@return** [T?] The first matching record or nil
        def find_by(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any)))
          where(conditions).first
        end

        # Find record by attributes with hash syntax
        # - **@param** fields [Hash] The conditions using hash syntax
        # - **@return** [T?] The first matching record or nil
        def find_by(**fields)
          ColumnCheck.keys!(T, fields)
          where(**fields).first
        end

        # Find record by attributes, raises if not found
        # - **@param** conditions [Hash] The conditions to search by
        # - **@return** [T] The first matching record
        def find_by!(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any)))
          result = find_by(conditions)
          raise DB::NoResultsError.new("No records found with conditions: #{conditions}") unless result
          result
        end

        # Find record by attributes, raises if not found (hash syntax)
        # - **@param** fields [Hash] The conditions using hash syntax
        # - **@return** [T] The first matching record
        def find_by!(**fields)
          result = find_by(**fields)
          raise DB::NoResultsError.new("No records found with conditions: #{fields}") unless result
          result
        end

        # Yields each matching record, loading them `batch_size` at a time (see `find_in_batches`).
        def find_each(batch_size : Int32 = 1000, & : T ->)
          find_in_batches(batch_size) { |batch| batch.each { |record| yield record } }
        end

        # Yields the matching records in batches of up to `batch_size`, ignoring the query's
        # limit and offset. An unordered, unshaped query pages by primary key
        # (`WHERE pk > last ORDER BY pk LIMIT n`), so rows deleted mid-iteration never shift
        # later rows; any other query pages by OFFSET in its order, ties broken by primary key.
        def find_in_batches(batch_size : Int32 = 1000, & : Array(T) ->)
          raise ArgumentError.new("batch_size must be positive, got #{batch_size}") unless batch_size > 0
          primary_key = primary_key_column(@query) if !@query.order_by? && !shapes_rows?(@query)
          if primary_key
            batches_by_key(primary_key, batch_size) { |batch| yield batch }
          else
            batches_by_offset(batch_size) { |batch| yield batch }
          end
        end

        # A join can repeat a row; each batch yields it once, and `pk > last` skips it after.
        private def batches_by_key(primary_key : String, batch_size : Int32, &)
          ordered = unscope(:offset).tap(&.query.order(primary_key)).limit(batch_size)
          page = ordered
          loop do
            rows = page.all
            batch = rows.uniq(&._cql_key)
            yield batch unless batch.empty?
            break if rows.size < batch_size
            page = ordered.clone_builder.tap(&.query.where_gt(primary_key, keyset_value(rows.last._cql_key!)))
          end
        end

        private def batches_by_offset(batch_size : Int32, &)
          ordered = clone_builder.tap { |builder| break_ties_by_primary_key(builder.query) }
          offset = 0
          loop do
            batch = ordered.limit(batch_size).offset(offset).all
            yield batch unless batch.empty?
            break if batch.size < batch_size
            offset += batch_size
          end
        end

        # Appends the primary key ASC so rows tied on the ORDER BY keep one place across pages.
        # A GROUP BY, DISTINCT ON, or DISTINCT over an explicit select cannot sort by a column it hides.
        private def break_ties_by_primary_key(query : Query) : Nil
          selected = !query.columns.empty? || query.select_expressions?
          return if query.group_by? || query.having || query.distinct_on? || (query.distinct? && selected)
          @query.schema.fetch_table(T.table, model: T.name).primary_key_columns.each do |key|
            query.order_by.put_if_absent(key, Expression::Ordering.asc)
          end
        end

        # Binds keys outside `DB::Any` (UUID) by their string form.
        private def keyset_value(id) : DB::Any
          id.is_a?(DB::Any) ? id : id.to_s
        end

        # Extract column values from all matching records
        # - **@param** columns [Symbol*] The columns to extract
        # - **@return** [Array] Array of values or arrays if multiple columns
        def pluck(*columns : Symbol, as as_kind)
          if columns.size == 1
            self.select(columns.first).all(as: as_kind)
          else
            self.select(*columns).all(as: as_kind)
          end
        end

        # The columns the block names, read from every matching row and typed by the model's properties: one column
        # gives `Array(V)`, a tuple of columns `Array({A, B})`, and a nullable property reads as `V?`. A joined
        # model's columns are reached by its association, as in `where { }`; after `left_joins`, mark them `.nullable`
        # (`author.name.nullable`), since a row with no match reads NULL. The block's columns replace any earlier
        # `select`.
        #
        # ```
        # User.where(active: true).pluck { name }                          # => Array(String)
        # User.order_by(id: :asc).pluck { {id, nickname} }                 # => Array({Int64, String?})
        # Post.joins(:author).pluck { {title, author.name} }               # => Array({String, String})
        # Post.left_joins(:author).pluck { {title, author.name.nullable} } # => Array({String, String?})
        # ```
        def pluck(&)
          columns = T.cql_columns
          selected = with columns yield columns
          plucked(selected)
        end

        # The rows of `pluck { }` for the columns the block returned.
        protected def plucked(selected : C) forall C
          query = @query.clone
          query.columns.clear
          query.select_expressions.clear if query.select_expressions?
          {% begin %}
            {% tuple = C < Tuple %}
            {% kinds = tuple ? C.type_vars : [C] %}
            {% values = [] of Nil %}
            {% for kind in kinds %}
              {% col = kind.union? ? nil : ([kind] + kind.ancestors).find(&.name.starts_with?("CQL::DSL::Col(")) %}
              {% unless col %}
                {% raise "CQL pluck: the block must return a column of #{T} or a tuple of them (`pluck { {id, name} }`), got #{kind}" %}
              {% end %}
              {% value = col.type_vars[0] %}
              {% values << (kind <= CQL::DSL::Nullable ? "::Union(#{value}, ::Nil)".id : value) %}
            {% end %}
            {% if tuple %}
              {% for index in 0...kinds.size %}
                query.select_expressions << Expression::AliasedColumn.new(selected[{{ index }}].expression, :pluck_{{ index }})
              {% end %}
              rows = [] of { {{ values.splat }} }
              query.each_row { |rs| rows << { {% for value in values %} CQL::DSL.read(rs, {{ value }}), {% end %} } }
            {% else %}
              query.select_expressions << Expression::AliasedColumn.new(selected.expression, :pluck_0)
              rows = [] of {{ values[0] }}
              query.each_row { |rs| rows << CQL::DSL.read(rs, {{ values[0] }}) }
            {% end %}
            rows
          {% end %}
        end

        # The first matching row of `pluck { ... }`, or nil: `User.order_by(id: :desc).pick { {id, name} }`.
        def pick(&)
          columns = T.cql_columns
          limited_to(1).plucked(with columns yield columns).first?
        end

        # Extract a single column value from the first matching record
        # - **@param** column [Symbol] The column to extract
        # - **@return** [DB::Any?] The value or nil if no records
        def pick(column : Symbol, as as_kind = DB::Any)
          self.select(column).first(as_kind)
        end

        # Get array of primary key values
        # - **@return** [Array] Array of primary key values
        def ids(as as_kind = Int64)
          query = @query.clone
          query.columns.clear
          query.select_expressions.clear if query.select_expressions?
          query.columns << T.cql_column(T.primary_key_column)
          query.all(as: as_kind)
        end

        # :nodoc:
        # `ids` for a composite key: the key of every row as the tuple *kind*, reading the key's columns only.
        def _key_tuples(as kind : K.class) : Array(K) forall K
          table = @query.schema.fetch_table(T.table, model: T.name)
          query = @query.clone
          query.columns.clear
          query.select_expressions.clear if query.select_expressions?
          query.columns.concat(T.primary_key_columns.map { |name| table.fetch_column(name) })
          keys = [] of K
          {% begin %}
            query.each_row { |rs| keys << { {% for type in K.type_vars %} CQL::DSL.read(rs, {{ type }}), {% end %} } }
          {% end %}
          keys
        end

        # The ids `delete_all` and `update_all` act on, once each, in the query's order when *ordered*. The order decides
        # the rows only under a limit or offset. There, a DISTINCT query's ids are read from the rows it
        # selects: PostgreSQL refuses DISTINCT beside an ORDER BY column an id-only select list lacks.
        protected def selected_ids(ordered : Bool) : Array
          {% if T.has_method?(:_cql_composite_key) %}
            # A composite key cannot be plucked as one column: its tuples are read from the selected rows
            rows = (ordered || @query.limit || @query.offset) ? self : unscope(:order)
            rows.selected_rows.compact_map(&._cql_key).uniq!
          {% else %}
            if @query.limit || @query.offset
              return ids_of_selected_rows if @query.distinct? || @query.distinct_on?
              ids(as: T.stored_id_type).uniq
            elsif ordered
              unscope(:distinct).ids(as: T.stored_id_type).uniq
            else
              unscope(:order).ids(as: T.stored_id_type)
            end
          {% end %}
        end

        # Reads the model's own columns whatever the query selected, without preloads.
        private def ids_of_selected_rows : Array
          selected_rows.map { |record| CQL::ActiveRecord::IdChunks.bound(record._cql_key) }.uniq!
        end

        # The rows the query selects, read as records of the model's own columns, without preloads.
        protected def selected_rows : Array(T)
          query = @query.clone
          query.columns.clear
          query.select_expressions.clear if query.select_expressions?
          query.columns.concat(@query.schema.fetch_table(T.table, model: T.name).columns.values)
          query.all(as: T)
        end

        # Get maximum value of a column
        # - **@param** column [Symbol] The column to find maximum
        # - **@return** [DB::Any?] The maximum value or nil
        def maximum(column : Symbol)
          max(column)
        end

        # Get minimum value of a column
        # - **@param** column [Symbol] The column to find minimum
        # - **@return** [DB::Any?] The minimum value or nil
        def minimum(column : Symbol)
          min(column)
        end

        # Get average value of a column
        # - **@param** column [Symbol] The column to average
        # - **@return** [Float64?] The average value or nil
        def average(column : Symbol)
          avg(column)
        end

        # Get distinct values for a column
        # - **@param** column [Symbol] The column to get distinct values
        # - **@return** [Array(DB::Any)] Array of distinct values
        def distinct_values(column : Symbol, as as_kind = DB::Any)
          distinct.select(column).all(as: as_kind)
        end

        # Replace existing order clause
        # - **@param** fields [Symbol*] The fields to order by
        # - **@return** [QueryBuilder(T)] Self for chaining
        def reorder(*fields : Symbol | String)
          clone_builder.tap(&.query.reorder(*fields))
        end

        # Replace existing order clause with hash syntax
        # - **@param** fields [Hash] The fields and directions to order by
        # - **@return** [QueryBuilder(T)] Self for chaining
        def reorder(**fields)
          clone_builder.tap(&.query.reorder(**fields))
        end

        # Reverse the order of records
        # - **@return** [QueryBuilder(T)] Self for chaining
        def reverse_order
          clone_builder.tap(&.query.reverse_order)
        end

        # Remove specific scopes
        # - **@param** scope_type [Symbol] The type of scope to remove
        # - **@return** [QueryBuilder(T)] Self for chaining
        def unscope(scope_type : Symbol)
          clone_builder.tap(&.query.unscope(scope_type))
        end

        # Replaces the conditions on the named columns, a default scope's included:
        # `Post.rewhere(published: false)`. Negations of them go too; other conditions, raw SQL and OR
        # groups stay.
        def rewhere(**fields) : self
          ColumnCheck.keys!(T, fields)
          clone_builder.tap(&.query.rewhere(**T.cql_normalized(fields)))
        end

        # :ditto:
        def rewhere(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any))) : self
          clone_builder.tap(&.query.rewhere(conditions))
        end

        # Replaces the selected columns: `select(:id).reselect(:name)` reads only `name`. Takes column names
        # only; use `unscope(:select).select(...)` for the other `select` forms.
        def reselect(*columns : Symbol)
          unscope(:select).select(*columns)
        end

        # Replaces the grouping: `group(:role).regroup(:country)`. `group` already replaces; this names it.
        def regroup(*columns : Symbol | String) : self
          unscope(:group).group(*columns)
        end

        # Keeps only the named parts and drops the others `unscope` knows: `relation.only(:where, :order)`.
        # Without `:where` it drops every condition, a soft-delete filter and `none` included.
        def only(*parts : Symbol) : self
          clone_builder.tap(&.query.only(*parts))
        end

        # Records read through the relation raise `CQL::ReadOnlyRecord` on `save`, `update!`, `touch`, `delete!`
        # and `restore!`, and the relation refuses `delete_all` and `update_all`: `Post.readonly.where(...)`.
        # `readonly(false)` lifts it; chain calls, `unscope`, `only`, `merge`, `or` and `and` keep it.
        def readonly(value : Bool = true) : self
          clone_builder.tap(&.query.readonly = value)
        end

        # Whether the relation is `readonly`.
        def readonly? : Bool
          @query.readonly?
        end

        # Records read through the relation are strict (`CQL::ActiveRecord::StrictLoading`): reading an association
        # that was not preloaded raises `CQL::StrictLoadingViolationError`, as do the records `preload` reads for
        # them. `Post.strict_loading.preload(:user)`; `strict_loading(false)` reads them lifted, also on a model
        # that is `strict_loading_by_default`; chain calls keep it.
        def strict_loading(value : Bool = true) : self
          clone_builder.tap(&.query.strict_loading = value)
        end

        # Whether the relation is `strict_loading`.
        def strict_loading? : Bool
          @query.strict_loading?
        end

        private def check_writable!(action : String) : Nil
          raise CQL::ReadOnlyRecord.new("This #{T.name} relation is read-only: cannot #{action}") if readonly?
        end

        # Deletes the matching records and returns how many. A model with destroy callbacks or
        # `dependent:` strategies deletes each record so they run, all in one transaction: the ids are
        # read once, then at most *batch_size* records at a time are loaded and deleted, in the query's
        # order. The rows are locked as their ids are read, so another transaction cannot change them first. SQLite has no
        # row locks: there the other write is refused, or this call raises and deletes nothing. A query with an outer
        # join, DISTINCT, GROUP BY, a CTE or a sub-query in FROM reads them without a lock: a row changed in between is
        # deleted though it no longer matches. Other models delete by id in bulk (soft-deletable models set
        # `deleted_at`) and ignore *batch_size*; a row changed in between is kept or deleted as `update_all` says.
        def delete_all(batch_size : Int32 = DESTROY_BATCH_SIZE) : Int64
          check_writable!("delete_all")
          forget_loaded
          return write_selected { |keys, only| persistence_model.delete_ids(keys, only) } unless T.destroy_callbacks? || T.delete_applies_dependents?
          raise ArgumentError.new("batch_size must be positive, got #{batch_size}") unless batch_size > 0

          slice_size = {batch_size, @query.schema.adapter.dialect.max_bind_params // T.primary_key_columns.size}.min
          deleted = 0_i64
          @query.schema.transaction do
            with_row_locks.selected_ids(ordered: true).each_slice(slice_size) do |keys|
              deleted += records_with_keys(keys).count(&.delete!)
            end
          end
          deleted
        end

        # Sets *attrs* on the rows this relation selects, with no validations, callbacks or timestamps, and
        # returns how many rows changed. The keys are read through the relation (its conditions, joins,
        # order and limit), then updated by key: `User.where { age > 65 }.update_all(retired: true)`. The UPDATE tests
        # the relation's conditions again, so a row another transaction changed in between, so that it no longer
        # matches, is neither written nor counted. Conditions it cannot repeat (joins, sub-queries, raw SQL) are kept
        # true by locking the rows as they are read, on databases with row locks; a query with an outer join, DISTINCT,
        # GROUP BY or a CTE, a sharded schema and SQLite read those without a lock.
        # Values are `DB::Any` (pass a UUID as `.to_s`); the primary key cannot be set.
        def update_all(**attrs) : Int64
          ColumnCheck.keys!(T, attrs, ColumnCheck::Unjoined)
          update_all(T.cql_bindings(attrs))
        end

        # :ditto:
        def update_all(attrs : Hash(Symbol, DB::Any)) : Int64
          check_writable!("update_all")
          forget_loaded
          write_selected { |keys, only| persistence_model.update_ids(keys, attrs, only) }
        end

        # Adds each amount to its column on the rows this relation selects, in the database
        # (`views = COALESCE(views, 0) + ?`, so concurrent increments add up), with no validations, callbacks or
        # timestamps; returns how many rows changed. Rows are selected as `update_all` selects them; a negative
        # amount subtracts: `Post.where(id: ids).update_counters(views: 1, flags: -1)`.
        def update_counters(**counters : Int) : Int64
          ColumnCheck.keys!(T, counters, ColumnCheck::Unjoined)
          update_counters(counters.to_h.transform_values(&.to_i64))
        end

        # :ditto:
        def update_counters(counters : Hash(Symbol, Int64)) : Int64
          check_writable!("update_counters")
          forget_loaded
          write_selected { |keys, only| persistence_model.update_counter_ids(keys, counters, only) }
        end

        # Yields the keys of the rows this relation selects and the condition their write repeats, so rows that stopped
        # matching since are not written. Where it cannot be repeated the rows are locked as they are read, in one
        # transaction with the write.
        private def write_selected(&) : Int64
          only = RowCondition.of(@query)
          return yield(selected_ids(ordered: false), only) if only || !needs_row_locks?

          written = 0_i64
          @query.schema.atomically { written = yield(with_row_locks.selected_ids(ordered: false), nil) }
          written
        end

        # A relation without conditions selects a row whatever changes in it. A sharded schema's transaction needs a shard
        # chosen up front, which these statements do without.
        private def needs_row_locks? : Bool
          return false unless @query.where || @query.joins?
          row_lockable? && !@query.schema.source.is_a?(CQL::ShardedSource)
        end

        # This relation reading its rows `FOR UPDATE`, where the database and the query allow it.
        private def with_row_locks : self
          row_lockable? && !@query.row_lock ? with_query(&.lock) : self
        end

        # PostgreSQL refuses `FOR UPDATE` beside DISTINCT and GROUP BY, and on the optional side of an outer join.
        private def row_lockable? : Bool
          return false unless @query.schema.adapter.dialect.supports_row_locks?
          return false if @query.distinct? || @query.distinct_on? || @query.group_by? || @query.having || @query.ctes?
          return false if @query.query_tables.each_value.any? { |info| info[:table].is_a?(CQL::DerivedTable) }
          !@query.joins? || @query.joins.all? { |join| join.join_type.inner? || join.join_type.cross? }
        end

        # How many records `delete_all` loads at a time when it has to run their destroy callbacks.
        DESTROY_BATCH_SIZE = 500

        # The records with *keys*, in that order, loaded by key alone: the keys were read through the
        # query's conditions and joins, which an earlier record's callbacks may no longer satisfy.
        private def records_with_keys(keys : Array) : Array(T)
          by_key = QueryBuilder(T).new(@query.clone, @model_class, @preload_specs.dup)
            .tap(&.query.unscope(:select, :where, :joins, :order, :limit, :offset, :group, :having, :distinct, :lock))
            .where_primary_key(keys).all.index_by(&._cql_key)
          keys.compact_map { |key| by_key[T.id_from(key)]? }
        end

        # Return a QueryBuilder that will return no results
        # - **@return** [QueryBuilder(T)] A query builder that returns no results
        def none
          # Create a query with an impossible condition
          none_query = CQL::Query.new(@query.schema)
          # Set up the FROM clause with the model's table
          table = @model_class.table
          none_query.from(table)
          # Never true, whatever the primary key's type
          none_query.where("1 = 0")
          none_query.readonly = readonly?
          none_query.strict_loading = @query.strict_loading
          none_query.create_with = @query.create_with.dup
          none_query.group_by.concat(@query.group_by) if @query.group_by? # so grouped aggregates answer {}
          QueryBuilder(T).new(none_query, @model_class)
        end

        # Check if many records exist (more than one)
        # - **@return** [Bool] True if more than one record exists
        def many?
          if records = memo
            return records.size > 1
          end
          returns_at_least?(2)
        end
      end

      # A builder after `select(:a, :b)`: it keeps the whole chain API, but results
      # are `T::Row` records carrying only the selected columns. *R* is `T::Row`, given
      # as a type argument because an `include` cannot name a constant of `T`.
      class PartialBuilder(T, R) < QueryBuilder(T)
        include Enumerable(R)
        include SqlMethods(T)

        @rows : Array(R)? = nil
        @pending_rows : CQL::Promise(Array(R))? = nil

        def to_a : Array(R)
          loaded_rows.dup
        end

        def load : self
          loaded_rows
          self
        end

        def reload : self
          @rows = nil
          load
        end

        private def loaded_rows : Array(R)
          @rows ||= begin
            if pending = @pending_rows
              pending.await.tap { @pending_rows = nil }
            else
              all
            end
          end
        end

        def load_async : self
          return self if @rows || @pending_rows
          @pending_rows = async { all }
          self
        end

        private def memo
          @rows
        end

        protected def forget_loaded : Nil
          @rows = nil
          @pending_rows = nil
          super
        end

        def first(n : Int) : Array(R)
          if rows = @rows
            return rows.first(n)
          end
          limited_to(n).all
        end

        def first? : R?
          if rows = @rows
            return rows.first?
          end
          first
        end

        def includes?(record : R) : Bool
          loaded_rows.includes?(record)
        end

        # A column select yields rows, not records: compare against a row.
        def includes?(record : T) : Bool
          raise ArgumentError.new("includes? on a column select takes a #{R}, not a #{T}")
        end

        def preload(*associations) : self
          raise ArgumentError.new("preload is not supported after a partial select")
        end

        def eager_load(*associations) : self
          raise ArgumentError.new("eager_load is not supported after a partial select")
        end

        def all
          @query.all(R)
        end

        def first(as as_kind = R)
          @query.first(as_kind)
        end

        def first!(as as_kind = R)
          @query.first!(as_kind)
        end

        def last(as as_kind = R)
          last_row(@query, as_kind)
        end

        def last(n : Int) : Array(R)
          last_of(n, @rows, &.all)
        end

        # A column select reads rows, not records: find them with `where(id: ...)` instead.
        def find(keys : Array) : Array(T)
          raise ArgumentError.new("find(keys) is not supported after a column select: use where(id: keys)")
        end

        def last!(as as_kind = R)
          last(as_kind) || raise DB::NoResultsError.new("No records found")
        end

        def each(& : R ->)
          loaded_rows.each { |record| yield record }
        end
      end
    end
  end
end
