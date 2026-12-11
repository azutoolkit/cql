module CQL
  # Collects the changes to one table inside a `Schema#alter` block, which runs them as
  # `ALTER TABLE` (and index) statements and updates the table's declaration.
  #
  # **Example**
  #
  # ```
  # schema.alter :users do
  #   add_column :phone, String, null: true
  #   rename_column :phone, :mobile
  #   add_index :mobile
  # end
  # ```
  class AlterTable
    def add_column(*args, sql_type : Symbol, **options)
      add_column(*args, **options, sql_type: SQLType.parse(sql_type.to_s))
    end

    def change_column(*args, sql_type : Symbol, **options)
      change_column(*args, **options, sql_type: SQLType.parse(sql_type.to_s))
    end

    Log = CQL::ConfiguredLog
    # In declaration order, each built against the table as it was named then, so a later
    # `rename_table` in the same block does not rename the statements before it.
    @statements = [] of Expression::AlterTable | Expression::AlterAction
    private getter schema : CQL::Schema
    private getter table : CQL::Table

    def initialize(@table : CQL::Table, @schema : CQL::Schema)
    end

    # Adds a new column to the table.
    #
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** type [T.class] the Crystal type of the column
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: true)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** size [Int32, nil] the size of the column (default: nil)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    #
    # **Example**  Adding new columns
    # ```
    # schema.alter :users do
    #   add_column :phone, String
    #   add_column :score, Int32, null: false, default: 0, index: true
    # end
    # ```
    def add_column(
      name : Symbol,
      type : T.class,
      as as_name : String? = nil,
      null : Bool = true,
      default : DB::Any = nil,
      unique : Bool = false,
      size : Int32? = nil,
      index : Bool = false,
      sql_type : SQLType? = nil,
    ) forall T
      new_column = Column(T).new(name, as_name, null, default, unique, size, sql_type: sql_type)
      new_column.table = @table
      @table.columns[name] = new_column
      alter Expression::AddColumn.new(new_column.dup)
      add_column_index(new_column, unique) if index
      @table.columns_changed!
    end

    # Like `add_index`, the index is created but not recorded in the table's declared indexes.
    private def add_column_index(column : BaseColumn, unique : Bool) : Nil
      column_index = Index.new(as_declared, [column.name], unique)
      column.index = column_index
      @statements << Expression::CreateIndex.new(column_index)
    end

    # Removes a column from the table. The column need not be declared in the schema: the database
    # reports a column it does not have.
    #
    # - **@param** column [Symbol] the name of the column to be removed
    #
    # **Example**  Removing a column
    # ```
    # schema.alter :users do
    #   remove_column :age
    # end
    # ```
    def remove_column(column : Symbol)
      @table.columns.delete(column)
      alter Expression::DropColumn.new(column.to_s)
      @table.columns_changed!
    end

    @[Deprecated("Use `remove_column` instead")]
    def drop_column(column : Symbol)
      remove_column(column)
    end

    # Renames a column in the table.
    #
    # - **@param** old_name [Symbol] the current name of the column
    # - **@param** new_name [Symbol] the new name for the column
    #
    # **Example**  Renaming a column
    #
    # ```
    # schema.alter :users do
    #   rename_column :email, :user_email
    # end
    # ```
    def rename_column(old_name : Symbol, new_name : Symbol)
      column = @table.columns[old_name]? || raise CQL::Error.new("#{@table.table_name} has no column #{old_name} to rename")
      column.table = @table
      alter Expression::RenameColumn.new(column.dup, new_name.to_s)
      # A renamed copy, so the declaration captured before the alter keeps the column as it was.
      renamed = column.dup
      renamed.name = new_name
      @table.columns.delete(old_name)
      @table.columns[new_name] = renamed
      @table.columns_changed!
    end

    # Changes the type of a column in the table. Not on SQLite, which raises `CQL::SQLiteUnsupportedFeatureError`.
    #
    # - **@param** name [Symbol] the name of the column to be changed
    # - **@param** type [T.class] the new Crystal type for the column
    #
    # **Example**  Changing the type of a column
    # ```
    # schema.alter :users do
    #   change_column :age, Int64
    # end
    # ```
    def change_column(name : Symbol, type : T.class, sql_type : SQLType? = nil) forall T
      new_column = redeclared(name, type)
      new_column.sql_type = sql_type
      new_column.table = @table
      alter Expression::ChangeColumn.new(new_column.dup, type)
      @table.columns[name] = new_column
      @table.columns_changed!
    end

    # *name* declared as *type*, keeping its null, default, unique, index and version number, and a primary key a
    # primary key. Its size starts over, as `change_column` takes no `size:`, and its select alias (`as:`) is dropped.
    # A column the schema does not declare is nullable: nothing says otherwise.
    private def redeclared(name : Symbol, type : T.class) : Column(T) forall T
      declared = @table.columns[name]?
      return Column(T).new(name, null: true) unless declared
      if declared.is_a?(PrimaryKey)
        return PrimaryKey(T).new(name, auto_increment: declared.auto_increment?, default: declared.default)
      end
      Column(T).new(name, null: declared.null?, default: declared.default, unique: declared.unique?,
        index: declared.index?, version_number: declared.version_number?)
    end

    # Renames the table.
    #
    # - **@param** new_name [Symbol] the new name for the table
    #
    # **Example**  Renaming the table
    # ```
    # schema.alter :users do
    #   rename_table :members
    # end
    # ```
    def rename_table(new_name : Symbol)
      @statements << Expression::RenameTable.new(as_declared, new_name.to_s)
      schema.tables.delete(table.table_name)
      table.table_name = new_name
      schema.tables[new_name] = table
    end

    # Adds a foreign key to the table. `foreign_key` is the same method under the name used in a table block.
    #
    # - **@param** columns [Symbol | Array(Symbol)] the column or columns in the current table
    # - **@param** references [Symbol] the referenced table
    # - **@param** references_columns [Array(Symbol), Symbol, nil] the columns in the referenced table (default: its primary key)
    # - **@param** name [String, Symbol, nil] the optional name of the foreign key constraint
    # - **@param** on_delete [Symbol] the action on delete (default: :no_action)
    # - **@param** on_update [Symbol] the action on update (default: :no_action)
    #
    # Not on SQLite, which raises `CQL::SQLiteUnsupportedFeatureError`: declare foreign keys in `Schema#table` there.
    #
    # **Example**  Adding a foreign key
    # ```
    # schema.alter :posts do
    #   add_foreign_key :user_id, references: :users, name: :fk_posts_user, on_delete: :cascade
    # end
    # ```
    def add_foreign_key(
      columns local_columns : Symbol | Array(Symbol),
      references references_table : Symbol,
      references_columns : (Array(Symbol) | Symbol)? = nil,
      name : (String | Symbol)? = nil,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
    )
      local = [local_columns].flatten
      referenced = table.referenced_columns(references_table, references_columns)
      unless local.size == referenced.size
        raise ArgumentError.new("Number of local columns must match number of referenced columns")
      end

      alter Expression::AddForeignKey.new(ForeignKey.new(
        table: as_declared,
        columns: local,
        references_table: references_table,
        references_columns: referenced,
        name: name.try(&.to_s),
        on_delete: on_delete,
        on_update: on_update
      ))
    end

    # :ditto:
    def foreign_key(
      columns local_columns : Array(Symbol),
      references references_table : Symbol,
      references_columns : (Array(Symbol) | Symbol)? = nil,
      name : (String | Symbol)? = nil,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
    )
      add_foreign_key(local_columns, references_table, references_columns, name, on_delete, on_update)
    end

    # :ditto:
    def foreign_key(
      column local_column : Symbol,
      references references_table : Symbol,
      references_columns : (Array(Symbol) | Symbol)? = nil,
      name : (String | Symbol)? = nil,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
    )
      add_foreign_key(local_column, references_table, references_columns, name, on_delete, on_update)
    end

    # Removes a foreign key from the table. Not on SQLite, which raises `CQL::SQLiteUnsupportedFeatureError`.
    #
    # - **@param** name [Symbol | String] the name of the foreign key constraint
    #
    # **Example**  Removing a foreign key
    # ```
    # schema.alter :posts do
    #   remove_foreign_key :fk_posts_user
    # end
    # ```
    def remove_foreign_key(name : Symbol | String)
      alter Expression::DropForeignKey.new(name.to_s, @table.table_name.to_s)
    end

    @[Deprecated("Use `remove_foreign_key` instead")]
    def drop_foreign_key(name : Symbol)
      remove_foreign_key(name)
    end

    # Creates an index on the table. The index is created in the database but not recorded in the
    # table's declared indexes.
    #
    # - **@param** columns [Symbol | Array(Symbol)] the column or columns to be indexed
    # - **@param** unique [Bool] whether the index should be unique (default: false)
    # - **@param** name [String, Symbol, nil] the index name (default: `idx_<table>_<columns>`, as in a table block)
    #
    # **Example**  Creating an index
    # ```
    # schema.alter :users do
    #   add_index :email, unique: true
    #   add_index [:last_name, :first_name], name: "idx_users_full_name"
    # end
    # ```
    def add_index(columns : Symbol | Array(Symbol), unique : Bool = false, name : (String | Symbol)? = nil)
      @statements << Expression::CreateIndex.new(Index.new(as_declared, [columns].flatten, unique, name.try(&.to_s)))
    end

    @[Deprecated("Use `add_index(columns, unique:, name:)` instead")]
    def create_index(name : Symbol, columns : Array(Symbol), unique : Bool = false)
      add_index(columns, unique, name)
    end

    # Drops the index `add_index` creates on the same columns (`idx_<table>_<columns>`).
    # The argument is always a column: an index created under another name (`name:`, or the earlier
    # `create_index`) is dropped with `remove_index name: ...`. On SQLite and PostgreSQL the statement is
    # `DROP INDEX IF EXISTS`, so a name that matches nothing drops nothing and raises nothing.
    #
    # - **@param** columns [Symbol | Array(Symbol)] the indexed column or columns
    #
    # **Example**  Dropping an index by its columns
    # ```
    # schema.alter :users do
    #   remove_index :email
    # end
    # ```
    def remove_index(columns : Symbol | Array(Symbol))
      @statements << Expression::DropIndex.new(Index.new(as_declared, [columns].flatten))
    end

    # Drops an index by name.
    #
    # **Example**  Dropping a named index
    # ```
    # schema.alter :users do
    #   remove_index name: "idx_users_full_name"
    # end
    # ```
    def remove_index(*, name : String | Symbol)
      @statements << Expression::DropIndex.new(Index.new(as_declared, [] of Symbol, false, name.to_s))
    end

    @[Deprecated("Use `remove_index(name: ...)` instead")]
    def drop_index(name : Symbol)
      remove_index(name: name)
    end

    # The SQL of each statement, in declaration order. `Schema#alter` runs them one by one, so a
    # statement is never split on text inside it, such as a default value.
    #
    # **Example**  Generating SQL for alter table actions
    # ```
    # alter_table = CQL::AlterTable.new(schema.users, schema)
    # alter_table.add_column :phone, String
    # alter_table.statements(schema.new_generator) # => ["ALTER TABLE users ADD COLUMN phone TEXT"]
    # ```
    def statements(visitor : Expression::Visitor) : Array(String)
      @statements.map(&.accept(visitor))
    end

    # The statements as one script, each ended by `;` and a newline.
    def to_sql(visitor : Expression::Visitor) : String
      statements(visitor).join { |statement| "#{statement};\n" }
    end

    # Queues *action* as an `ALTER TABLE` statement on the table under its current name.
    private def alter(action : Expression::AlterAction) : Nil
      @statements << Expression::AlterTable.new(as_declared, action)
    end

    # The table under its current name: `rename_table` renames `table`, not this copy. Only the name is
    # isolated; the copy shares its columns, indexes and foreign keys with `table`.
    private def as_declared : CQL::Table
      table.dup
    end
  end
end
