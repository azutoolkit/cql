require "./expression/expressions"
require "./performance"
require "./renderable"
require "./statement_conditions"

module CQL
  # A delete query
  # This class represents a delete query
  # It provides methods for building a delete query
  # It also provides methods for executing the query
  #
  # All delete operations are automatically tracked by CQL::Performance when enabled.
  #
  # **Example** Deleting a record
  #
  # ```
  # AcmeDB.delete.from(:users).where(id: 1).commit
  # ```
  class Delete
    include Pinnable
    include Renderable
    include StatementConditions

    getter schema : Schema

    @table : Expression::Table? = nil
    @where : Expression::Where? = nil
    @back : Set(Expression::Column) = Set(Expression::Column).new
    @using : Expression::Table? = nil

    # Initialize the delete query
    # - **@param** schema [Schema] The schema to use
    # - **@return** [Delete] The delete query object
    #
    # **Example** Deleting a record
    #
    # ```
    # CQL::Delete.new(AcmeDB) # same as AcmeDB.delete
    #   .from(:users)
    #   .where(id: 1)
    #   .commit
    # ```
    def initialize(@schema : Schema)
    end

    # Executes the delete query and returns the result
    # The query execution is automatically tracked by CQL::Performance when enabled.
    # - **@return** [DB::ExecResult] The result of the query
    #
    # **Example** Deleting a record
    #
    # ```
    # result = AcmeDB.delete.from(:users).where(id: 1).commit
    # result.rows_affected
    # ```
    def commit
      query, params = to_sql
      CQL::Execution.run(executor, query, params, :delete) { |connection| connection.exec(query, args: params) }
    end

    # Sets the table to delete from
    # - **@param** table [Symbol] The name of the table
    # - **@return** [self] The current instance
    # - **@raise** [ArgumentError] If the table does not exist
    #
    # **Example** Setting the table
    #
    # ```
    # AcmeDB.delete.from(:users)
    # ```
    def from(table : Symbol)
      @table = Expression::Table.new(find_table(table))
      self
    end

    # Sets the table to use in the using clause
    # - **@param** table [Symbol] The name of the table
    # - **@return** [self] The current instance
    # - **@raise** [ArgumentError] If the table does not exist
    #
    # **Example** Setting the using table
    # ```
    # AcmeDB.delete.from(:posts).using(:users)
    #   .where { (posts.user_id == users.id) & (users.active == false) }
    #   .to_sql(Expression::Generator.new(CQL::Adapter::Postgres))
    # # => {"DELETE FROM posts USING users WHERE (posts.user_id = users.id) AND (users.active = $1)", [false]}
    # ```
    #
    # MySQL renders `DELETE FROM posts USING posts, users ...`; SQLite has no such form, so generating the SQL
    # raises `CQL::DialectError` there.
    def using(table : Symbol)
      @using = Expression::Table.new(find_table(table))
      self
    end

    # Sets the WHERE clause using a block evaluated on an `Expression::FilterBuilder`,
    # where the FROM and USING tables are reachable by name
    # - **@return** [self] The current instance
    #
    # **Example** Setting the where clause
    #
    # ```
    # AcmeDB.delete.from(:users).where { users.name == "John" }
    # ```
    def where(&)
      # Construct the QueryTableInfo hash expected by FilterBuilder
      query_tables_hash = Hash(String, Query::QueryTableInfo).new

      # Add the main table
      main_tbl_expr = @table.not_nil!
      main_tbl = main_tbl_expr.table
      main_tbl_name_str = main_tbl.table_name.to_s
      query_tables_hash[main_tbl_name_str] = {table: main_tbl, alias: main_tbl_name_str}

      # Add the USING table if present
      if using_expr = @using
        using_tbl = using_expr.table
        using_tbl_name_str = using_tbl.table_name.to_s
        # Avoid overwriting if alias is same as main table name (unlikely but possible)
        if query_tables_hash.has_key?(using_tbl_name_str)
          # Handle potential alias clash if necessary, though default naming prevents this.
          # For now, assume distinct table names or raise error.
          raise "Alias conflict: USING table name '#{using_tbl_name_str}' is the same as the FROM table name." if using_tbl_name_str == main_tbl_name_str
          # If alias is different, it's fine.
        else
          query_tables_hash[using_tbl_name_str] = {table: using_tbl, alias: using_tbl_name_str}
        end
      end

      builder = with Expression::FilterBuilder.new(query_tables_hash) yield
      merge_where(builder.condition)
      self
    end

    # Sets the columns to return after the delete (`RETURNING`; not on SQLite)
    # - **@param** columns [Symbol*] The columns to return
    # - **@return** [self] The current instance
    # - **@raise** [Exception] If the column does not exist
    #
    # **Example** Setting the columns to return
    # ```
    # AcmeDB.delete.from(:users).where(id: 1).back(:name, :age)
    # ```
    def back(*columns : Symbol)
      @back = columns.to_a.map { |column| Expression::Column.new(find_column(column)) }.to_set
      self
    end

    # Builds the delete expression
    # - **@return** [Expression::Delete] The delete expression
    # - **@raise** [Exception] If the table is not set
    #
    # **Example** Building the delete expression
    # ```
    # AcmeDB.delete.from(:users).where(id: 1).build
    # ```
    def build
      Expression::Delete.new(@table.not_nil!, @where, @back, @using)
    end

    private def find_table(name : Symbol) : Table
      @schema.tables[name]? || raise ArgumentError.new("Table #{name} not found")
    end

    private def find_column(name : Symbol) : BaseColumn
      table = @table.not_nil!.table
      table.columns[name]? || raise ArgumentError.new("Column #{name} not found in #{table.table_name}")
    end
  end
end
