module CQL
  # An index on a table: its columns, whether it is unique, and its name.
  # Declare one with `Table#index` (or `Table#add_index`) in a table block.
  #
  # **Example** Declaring an index
  #
  # ```
  # schema.table :members do
  #   primary :id, Int64
  #   column :name, String
  #   column :email, String
  #   index [:name, :email], unique: true
  # end
  # ```
  class Index
    MAX_NAME_LENGTH = 63

    # What the index is on, in key order: a `Symbol` is a column, a `String` an expression written as
    # the database takes it (`"lower(email)"`).
    getter keys : Array(Symbol | String)
    getter? unique : Bool
    getter table : Table
    property name : String? = nil
    # The condition of a partial index (`WHERE ...`), nil for an index on every row.
    getter where : String?

    # Create a new index instance on a table
    # - **@param** : table (Table) - The table to create the index on
    # - **@param** : keys (Array) - The columns (`Symbol`) and expressions (`String`) to index
    # - **@param** : unique (Bool) - Whether the index should be unique (default: false)
    # - **@param** : name (String, nil) - The name of the index (default: nil; an expression needs one)
    # - **@param** : where (String, nil) - The condition of a partial index (default: nil)
    #
    # **Example**
    #
    # ```
    # index = CQL::Index.new(schema.users, [:name, :email], unique: true)
    # ```
    def initialize(@table : Table, keys : Array, @unique : Bool = false, @name : String? = nil, @where : String? = nil)
      @keys = keys.map(&.as(Symbol | String))
      if @name.nil? && expression?
        raise ArgumentError.new("An index on an expression (#{expressions.join(", ")}) needs a name: on #{@table.table_name}")
      end
      raise ArgumentError.new("The expression of an index on #{@table.table_name} is empty") if expressions.any?(&.blank?)
      raise ArgumentError.new("where: of an index on #{@table.table_name} is empty") if @where.try(&.blank?)
    end

    # The indexed columns, without the expressions.
    def columns : Array(Symbol)
      @keys.select(Symbol)
    end

    # The indexed expressions, without the columns.
    def expressions : Array(String)
      @keys.select(String)
    end

    def expression? : Bool
      @keys.any?(String)
    end

    # The index name: the explicit name, or `idx_<table>_<columns>`.
    # Index names are schema-wide in SQLite and PostgreSQL, so the default includes the table.
    #
    # **Example**
    #
    # ```
    # CQL::Index.new(schema.users, [:name, :email]).index_name # => "idx_users_name_email"
    # ```
    def index_name : String
      @name || "idx_#{table.table_name}_#{columns.join("_")}"
    end
  end
end
