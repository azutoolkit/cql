require "./expression/expressions"
require "./performance"
require "./renderable"
require "./statement_conditions"

module CQL
  #
  # The `CQL::Update` class represents an SQL UPDATE statement.
  #
  # All update operations are automatically tracked by CQL::Performance when enabled.
  #
  # **Example**
  #
  # ```
  # AcmeDB.update
  #   .table(:users)
  #   .set(name: "John", age: 30)
  #   .where { users.id == 1 }
  #   .commit
  # ```
  #
  # ## Usage
  #
  # - `initialize(schema : Schema)` - Initializes a new instance of `CQL::Update` with the given schema (`schema.update` does the same).
  # - `commit : DB::ExecResult` - Executes the update query and returns the result.
  # - `to_sql(gen : Expression::Generator? = nil) : {String, Array(DB::Any)}` - Generates the SQL query and parameters.
  # - `table(table : Symbol) : self` - Sets the table to update.
  # - `set(setters : Hash(Symbol, DB::Any)) : self` - Sets the column values to update using a hash.
  # - `set(**fields) : self` - Sets the column values to update using keyword arguments.
  # - `where(&block) : self` - Sets the WHERE clause using a block.
  # - `where(**fields) : self` - Sets the WHERE clause using keyword arguments.
  # - `where(attr : Hash(Symbol, DB::Any)) : self` - Sets the WHERE clause using a hash.
  # - `with_optimistic_lock(version : Int32, column : Symbol? = nil) : self` - Checks and bumps a version column.
  # - `back(*columns : Symbol) : self` - Sets the columns to return after the update.
  # - `build : Expression::Update` - Builds the `Expression::Update` object.
  class Update
    include Pinnable
    include Renderable
    include StatementConditions

    @table : Expression::Table? = nil
    @setters : Array(Expression::Setter) = [] of Expression::Setter
    @where : Expression::Where? = nil
    @back : Set(Expression::Column) = Set(Expression::Column).new
    @version_value : Int32? = nil
    @version_column : Symbol? = nil

    getter schema : Schema

    def initialize(@schema : Schema)
    end

    # :nodoc:
    def shard_scope : Sharding::Scope?
      Sharding::Scan.scope(build) if @table
    end

    # Enables optimistic locking for this update: the row must still hold *version*,
    # which is incremented; `commit` raises `CQL::OptimisticLockError` when no row matched.
    # `to_sql` and `commit` add the check and the next version each time, leaving the builder as it was.
    # - **@param** version [Int32] the current version value to check against
    # - **@param** column [Symbol?] the name of the version column (default: the table's version column, or `version`)
    # - **@return** [self] the current instance
    #
    # **Example** Using optimistic locking (the table needs a version column)
    # ```
    # AcmeDB.update
    #   .table(:users)
    #   .set(name: "John", age: 30)
    #   .where(id: 1)
    #   .with_optimistic_lock(version: 5)
    #   .commit
    # ```
    def with_optimistic_lock(version : Int32, column : Symbol? = nil)
      @version_value = version
      @version_column = column
      self
    end

    # Executes the update query and returns the result.
    # The query execution is automatically tracked by CQL::Performance when enabled.
    # - **@return** [DB::ExecResult] the result of the query
    #
    # **Example**
    # ```
    # result = AcmeDB.update
    #   .table(:users)
    #   .set(name: "John", age: 30)
    #   .where { users.id == 1 }
    #   .commit
    # result.rows_affected
    # ```
    def commit
      query, params = to_sql
      result = CQL::Execution.run(executor, query, params, :update, shard: shard_target) { |connection| connection.exec(query, args: params) }

      if (version = @version_value) && result.rows_affected == 0
        raise CQL::OptimisticLockError.new(expected_version: version)
      end

      result
    end

    # Sets the table to update.
    # - **@param** table [Symbol] the name of the table
    # - **@return** [self] the current instance
    # - **@raise** [ArgumentError] if the table does not exist
    #
    # **Example**
    # ```
    # AcmeDB.update.table(:users)
    # ```
    def table(table : Symbol)
      @table = Expression::Table.new(find_table(table))
      self
    end

    # Sets the column values to update using a hash.
    # - **@param** setters [Hash(Symbol, DB::Any)] the column values to update
    # - **@return** [self] the current instance
    #
    # **Example**
    # ```
    # values = {:name => "John", :age => 30} of Symbol => DB::Any
    # AcmeDB.update.table(:users).set(values).where(id: 1).commit
    # ```
    def set(setters : Hash(Symbol, DB::Any))
      build_setters(setters)

      self
    end

    # Sets the column values to update using keyword arguments.
    # - **@param** fields [NamedTuple] the column values to update
    # - **@return** [self] the current instance
    #
    # **Example**
    # ```
    # AcmeDB.update.table(:users).set(name: "John", age: 30).where(id: 1).commit
    # ```
    def set(**fields)
      build_setters(fields)

      self
    end

    # Adds each amount to its column where the row is updated (`views = COALESCE(views, 0) + ?`), atomically:
    # a negative amount subtracts. Combines with `set`; a column given twice keeps the last.
    #
    # ```
    # AcmeDB.update.table(:posts).increment(views: 1, likes: -1).where(id: 7).commit
    # ```
    def increment(**counters : Int)
      increment(counters.to_h.transform_values(&.to_i64))
    end

    # :ditto:
    def increment(counters : Hash(Symbol, Int64))
      resolved = counters.map { |name, amount| Expression::Increment.new(Expression::Column.new(find_column(name).writable!), amount) }
      resolved.each { |setter| assign(setter) }
      self
    end

    # Sets the WHERE clause using a block evaluated on an `Expression::FilterBuilder`,
    # where the table is reachable by name.
    # - **@return** [self] the current instance
    #
    # **Example**
    # ```
    # AcmeDB.update.table(:users).set(active: false).where { users.age < 18 }.commit
    # ```
    def where(&)
      tbl_expr = @table.not_nil!
      tbl = tbl_expr.table
      # FilterBuilder expects Hash(String, QueryTableInfo)
      # QueryTableInfo = NamedTuple(table: Table, alias: String)
      table_name_str = tbl.table_name.to_s
      # Use table name as alias for Update context
      query_table_info = {table: tbl, alias: table_name_str}
      query_tables_hash = {table_name_str => query_table_info}

      # Pass the correctly structured hash to FilterBuilder
      builder = with Expression::FilterBuilder.new(query_tables_hash) yield
      merge_where(builder.condition)
      self
    end

    # Sets the columns to return after the update (`RETURNING`; SQLite raises when SQL is generated).
    # - **@param** columns [Symbol*] the columns to return
    # - **@return** [self] the current instance
    #
    # **Example**
    # ```
    # AcmeDB.update
    #   .table(:users)
    #   .set(name: "John", age: 30)
    #   .where { users.id == 1 }
    #   .back(:name, :age)
    #   .to_sql(Expression::Generator.new(CQL::Adapter::Postgres))
    # # => {"UPDATE users SET name = $1, age = $2 WHERE users.id = $3 RETURNING users.name, users.age", ["John", 30, 1]}
    # ```
    #
    def back(*columns : Symbol)
      @back = columns.to_a.map { |column| Expression::Column.new(find_column(column)) }.to_set
      self
    end

    # Builds the `Expression::Update` object.
    # - **@return** [Expression::Update] the update expression
    # - **@raise** [Exception] if the table is not set
    #
    # **Example**
    # ```
    # AcmeDB.update.table(:users).set(name: "John").where(id: 1).build
    # ```
    #
    def build
      setters, where = @setters, @where
      if version = @version_value
        column = Expression::Column.new(version_column)
        check = Expression::Compare.new(column, "=", version.as(DB::Any))
        where = Expression::Where.new(where ? Expression::And.new(where.condition, check) : check)
        setters = setters.reject(&.column.column.same?(column.column))
        setters << Expression::Setter.new(column, (version + 1).as(DB::Any))
      end
      Expression::Update.new(@table.not_nil!, setters, where, @back)
    end

    # The column `with_optimistic_lock` checks: the one it names, else the table's version column, else `version`.
    private def version_column : BaseColumn
      table = @table.not_nil!.table
      if name = @version_column
        return table.fetch_column(name)
      end
      table.version_columns.first? || table.columns[:version]? ||
        raise CQL::Error.new("No version column found in table '#{table.table_name}', specify one with with_optimistic_lock(version, column)")
    end

    private def build_setters(setters)
      # Every column is resolved before one is assigned, so a refused column leaves the update unchanged
      resolved = [] of Expression::Setter
      setters.each do |k, v|
        column = find_column(k).writable!
        val = case v
              when JSON::Any then v.to_json.as(DB::Any)
              when Enum      then CQL::EnumStorage.value(v, column)
              else                v.as(DB::Any)
              end
        resolved << Expression::Setter.new(Expression::Column.new(column), val)
      end
      resolved.each { |setter| assign(setter) }
    end

    # A column is assigned once: setting it again replaces the earlier value, in place.
    private def assign(setter : Expression::Setter) : Nil
      index = @setters.index(&.column.column.same?(setter.column.column))
      index ? (@setters[index] = setter) : (@setters << setter)
    end

    private def find_table(name : Symbol) : Table
      @schema.fetch_table(name)
    end

    private def find_column(name : Symbol) : BaseColumn
      @table.not_nil!.table.fetch_column(name)
    end
  end
end
