require "./base_column"
require "./schema"

module CQL
  # Represents a table in the database: its columns, primary key, indexes and constraints,
  # and the DDL that creates, drops or truncates it.
  #
  # Tables are declared in a `Schema.define` block or with `Schema#table`, and read back by name.
  #
  # ## Usage
  #
  # ```
  # schema.table :tags do
  #   primary :id, Int64
  #   column :name, String
  # end
  #
  # tags = schema.tags
  # tags.create_sql # => "CREATE TABLE IF NOT EXISTS tags (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)"
  # tags.create!
  # tags.truncate!
  # tags.drop!
  # ```
  #
  class Table
    include QuotedNameCache

    def primary(*args, sql_type : Symbol, **options)
      primary(*args, **options, sql_type: SQLType.parse(sql_type.to_s))
    end

    def column(*args, sql_type : Symbol, **options)
      column(*args, **options, sql_type: SQLType.parse(sql_type.to_s))
    end

    def text(*args, sql_type : Symbol, **options)
      text(*args, **options, sql_type: SQLType.parse(sql_type.to_s))
    end

    def timestamp(*args, sql_type : Symbol, **options)
      timestamp(*args, **options, sql_type: SQLType.parse(sql_type.to_s))
    end

    def timestamps(*args, sql_type : Symbol, **options)
      timestamps(*args, **options, sql_type: SQLType.parse(sql_type.to_s))
    end

    # `collation:`, `comment:` and `precision:` on the helpers that declare a column: each sets the
    # option on the column the helper declares.
    {% for helper in %w[column text varchar] %}
      def {{helper.id}}(*args, collation : String | Symbol, **options)
        {{helper.id}}(*args, **options).tap(&.collation=(collation))
      end
    {% end %}

    {% for helper in %w[column integer bigint float double real text varchar boolean timestamp timestamptz date time json interval blob decimal enum_column] %}
      def {{helper.id}}(*args, comment : String, **options)
        {{helper.id}}(*args, **options).tap(&.comment=(comment))
      end
    {% end %}

    {% for helper in %w[column timestamp timestamptz time] %}
      def {{helper.id}}(*args, precision : Int32, **options)
        {{helper.id}}(*args, **options).tap(&.precision=(precision))
      end
    {% end %}

    # `array: true` makes the column an array of its type (PostgreSQL and CockroachDB; the others raise
    # when the table's SQL is built).
    {% for helper in %w[column integer bigint float double real text varchar boolean timestamp timestamptz date time json interval blob decimal] %}
      def {{helper.id}}(*args, array : Bool, **options)
        {{helper.id}}(*args, **options).tap(&.array=(array))
      end
    {% end %}

    # `generated: "price * quantity"` makes the column one the database computes; `stored: false` computes
    # it when read instead of keeping it in the row.
    {% for helper in %w[column integer bigint float double real text varchar boolean timestamp timestamptz date time json interval blob decimal] %}
      def {{helper.id}}(*args, generated : String, stored : Bool = true, **options)
        {{helper.id}}(*args, **options).tap(&.generate(generated, stored))
      end
    {% end %}

    # `zone: true` keeps the time zone where the database has a type for it: `timestamptz`.
    {% for helper in %w[column timestamp] %}
      def {{helper.id}}(*args, zone : Bool, **options)
        {{helper.id}}(*args, **options).tap(&.zone=(zone))
      end
    {% end %}

    def timestamps(*args, precision : Int32, **options)
      timestamps(*args, **options)
      {:created_at, :updated_at}.each { |name| columns[name].precision = precision }
    end

    Log = CQL::ConfiguredLog

    property table_name : Symbol

    getter columns : Hash(Symbol, BaseColumn) = {} of Symbol => BaseColumn
    # Bumped whenever `Schema#alter` changes the columns, so SQL rendered from them can be redone.
    getter columns_revision : Int32 = 0

    def columns_changed! : Nil
      @columns_revision += 1
    end

    # :nodoc:
    # Captures the name, columns, indexes and constraints that `Schema#alter` may change; the returned proc puts them back.
    def declaration_snapshot : ->
      name, columns = @table_name, @columns.dup
      indexes, uniques, checks, keys = @indexes.dup, @unique_constraints.dup, @check_constraints.dup, @foreign_keys.dup
      composite_key, comment = @composite_primary_key, @comment
      -> do
        @comment = comment
        @indexes, @unique_constraints, @check_constraints, @foreign_keys = indexes, uniques, checks, keys
        @composite_primary_key = composite_key
        restore_declaration(name, columns)
      end
    end

    private def restore_declaration(name : Symbol, columns : Hash(Symbol, BaseColumn)) : Nil
      unless name == @table_name
        @schema.tables.delete(@table_name) if @schema.tables[@table_name]?.try(&.same?(self))
        @schema.tables[name] = self
        @table_name = name
      end
      @columns = columns
      columns_changed!
    end

    @comment : String? = nil

    # The table's comment, nil when it has none.
    def table_comment : String?
      @comment
    end

    # :nodoc:
    def table_comment=(@comment : String?)
    end

    # Gives the table a comment, kept in the database: `COMMENT ON TABLE` after the table on PostgreSQL
    # and CockroachDB, `COMMENT='...'` in `CREATE TABLE` on MySQL. SQLite keeps none.
    #
    # **Example**
    #
    # ```
    # schema.table :posts do
    #   table_comment "One row per published post"
    #   primary :id, Int64
    # end
    # ```
    def table_comment(text : String) : String
      @comment = text
    end

    @primary : BaseColumn = PrimaryKey(Int32).new(:id)
    getter as_name : String?
    getter foreign_keys : Array(ForeignKey) = [] of ForeignKey
    getter unique_constraints : Array(UniqueConstraint) = [] of UniqueConstraint
    getter check_constraints : Array(CheckConstraint) = [] of CheckConstraint
    getter indexes : Array(Index) = [] of Index

    getter schema : Schema

    # Creates a new table instance. Applications declare tables with `Schema#table` instead.
    # - **@param** table_name [Symbol] The name of the table
    # - **@param** schema [Schema] The schema this table belongs to
    # - **@param** as_name [String, nil] An optional alias for the table
    # - **@raise** [Error] If the table name is invalid
    def initialize(@table_name : Symbol, @schema : Schema, @as_name : String? = nil)
      validate_table_name!
    end

    # :nodoc: Copy all mutable declaration state without sharing source ownership.
    def copy_declaration(schema : Schema) : Table
      copy = Table.new(@table_name, schema, @as_name)
      @columns.each do |name, column|
        copy.columns[name] = column.copy_declaration_to(copy)
      end
      @indexes.each do |index|
        cloned = copy.index(index.keys.dup, unique: index.unique?, name: index.name, where: index.where)
        @columns.each do |name, column|
          copy.columns[name].index = cloned if column.index?.try(&.same?(index))
        end
      end
      @foreign_keys.each do |key|
        copy.foreign_key(key.columns.dup, references: key.references_table, references_columns: key.references_columns.dup,
          name: key.name, on_delete: key.on_delete, on_update: key.on_update, deferrable: key.deferrable)
      end
      @unique_constraints.each { |constraint| copy.unique_constraints << UniqueConstraint.new(constraint.columns.dup, constraint.name) }
      @check_constraints.each { |constraint| copy.check_constraints << constraint.dup }
      copy.composite_primary_key = @composite_primary_key.try(&.dup)
      copy.table_comment = @comment
      copy
    end

    private def validate_table_name!
      if table_name.to_s.empty?
        raise Error.new("Table name cannot be empty")
      end
      if table_name.to_s.includes?(" ")
        raise Error.new("Table name cannot contain spaces")
      end
      if table_name.to_s[0].ascii_number?
        raise Error.new("Table name cannot start with a number")
      end
    end

    # Adds a foreign key constraint to the table.
    # - **@param** columns [Array(Symbol), Symbol] The column(s) in this table.
    # - **@param** references_table [Symbol] The table the foreign key references.
    # - **@param** references_columns [Array(Symbol), Symbol, nil] The column(s) in the referenced table. Defaults to the primary key of the referenced table if nil.
    # - **@param** name [String, nil] Optional name for the constraint.
    # - **@param** on_delete [Symbol] Action on delete (:cascade, :restrict, :set_null, :no_action). Default :no_action.
    # - **@param** on_update [Symbol] Action on update (:cascade, :restrict, :set_null, :no_action). Default :no_action.
    # - **@return** [ForeignKey] The created foreign key object.
    #
    # **Example**
    #
    # ```
    # schema.table :comments do
    #   primary :id, Int64
    #   column :post_id, Int64
    #   column :author_id, Int64
    #
    #   # References the primary key of `posts`
    #   foreign_key :post_id, references: :posts
    #
    #   # Explicit referenced column and ON DELETE CASCADE
    #   foreign_key [:author_id], references: :users, references_columns: [:id], on_delete: :cascade
    # end
    # ```
    #
    # Pass several columns in the array for a composite foreign key.
    def foreign_key(
      columns local_columns : Array(Symbol),
      references references_table : Symbol,
      references_columns : (Array(Symbol) | Symbol)? = nil,
      name : (String | Symbol)? = nil,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
      deferrable : Symbol? = nil,
    )
      ref_columns = referenced_columns(references_table, references_columns)
      unless local_columns.size == ref_columns.size
        raise ArgumentError.new("Number of columns (#{local_columns.join(", ")}) must match number of referenced columns (#{ref_columns.join(", ")})")
      end

      fk = ForeignKey.new(
        table: self,
        columns: local_columns,
        references_table: references_table,
        references_columns: ref_columns,
        name: name.try(&.to_s),
        on_delete: on_delete,
        on_update: on_update,
        deferrable: deferrable
      )
      @foreign_keys << fk
      fk
    end

    # Overload to accept a single column symbol
    def foreign_key(
      column local_column : Symbol,
      references references_table : Symbol,
      references_columns : (Array(Symbol) | Symbol)? = nil,
      name : (String | Symbol)? = nil,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
      deferrable : Symbol? = nil,
    )
      # Call the array version
      foreign_key(
        [local_column],
        references: references_table,
        references_columns: references_columns,
        name: name,
        on_delete: on_delete,
        on_update: on_update,
        deferrable: deferrable
      )
    end

    # A column that points at another table: the column, its index and its foreign key in one line.
    # The column is `<name>_id` and the table the plural of *name*; `column:` and `to:` name them
    # when the regular plural is wrong.
    #
    # **Example**
    #
    # ```
    # schema.table :comments do
    #   primary :id, Int64
    #   references :post, on_delete: :cascade # post_id BIGINT NOT NULL, indexed, foreign key to posts
    #   references :author, to: :users, null: true
    #   references :person, to: :people, foreign_key: false
    # end
    # ```
    #
    # Options: `type` (default `Int64`), `null` (default false), `index` (default true), `foreign_key`
    # (default true), `on_delete`, `on_update`, `deferrable` (`:immediate` or `:deferred`: the key is
    # checked at commit; not on MySQL or CockroachDB).
    #
    # `polymorphic: true` declares a reference to a row of any table: `<name>_id`, `<name>_type` (the
    # table's or model's name, a string) and one index on the pair, type first. It has no foreign key.
    #
    # ```
    # schema.table :comments do
    #   references :commentable, polymorphic: true # commentable_id, commentable_type, indexed together
    # end
    # ```
    macro references(name, *, to = nil, column = nil, polymorphic = false, **options)
      ::CQL::Inflector.reference(
        reference_column, polymorphic_reference, {{ name }},
        to: {{ to }}, column: {{ column }}, polymorphic: {{ polymorphic }}, {{ options.double_splat }}
      )
    end

    # :nodoc:
    # `deferrable:` says when a foreign key is checked, so a reference without one cannot take it.
    def self.refuse_deferrable_without_key!(deferrable : Symbol?, constrained : Bool) : Nil
      return if constrained || deferrable.nil?
      raise ArgumentError.new("deferrable: applies to the foreign key, and foreign_key: false declares none: leave out one of them")
    end

    # :nodoc:
    def self.refuse_polymorphic_key! : NoReturn
      raise ArgumentError.new("A polymorphic reference points at any table, so it has no foreign key: leave out foreign_key: true")
    end

    # What `references ..., polymorphic: true` declares, with both columns written out.
    def polymorphic_reference(
      id_column : Symbol,
      type_column : Symbol,
      type : T.class = Int64,
      null : Bool = false,
      index : Bool = true,
      foreign_key constrained : Bool = false,
    ) forall T
      Table.refuse_polymorphic_key! if constrained
      declared = column(id_column, type, null: null)
      varchar(type_column, null: null)
      index([type_column, id_column]) if index
      declared
    end

    # What `references` declares, with both names written out.
    def reference_column(
      name : Symbol,
      references references_table : Symbol,
      type : T.class = Int64,
      null : Bool = false,
      index : Bool = true,
      foreign_key constrained : Bool = true,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
      comment : String? = nil,
      deferrable : Symbol? = nil,
    ) forall T
      Table.refuse_deferrable_without_key!(deferrable, constrained)
      declared = column(name, type, null: null, index: index)
      declared.comment = comment
      if constrained
        foreign_key(name, references: references_table, name: reference_key_name(name), on_delete: on_delete, on_update: on_update, deferrable: deferrable)
      end
      declared
    end

    # The name `add_reference` gives the key, so `remove_reference` finds it whichever declared it.
    # A name that is no plain identifier, or too long for one, is left to the database.
    private def reference_key_name(column : Symbol) : String?
      name = "fk_#{@table_name}_#{column}"
      name if Identifier.valid?(name) && name.size <= Index::MAX_NAME_LENGTH
    end

    # The columns a foreign key to *references_table* points at: *references_columns* when given,
    # otherwise that table's primary key.
    def referenced_columns(references_table : Symbol, references_columns : (Array(Symbol) | Symbol)?) : Array(Symbol)
      case references_columns
      in Array(Symbol) then references_columns
      in Symbol        then [references_columns]
      in Nil           then primary_key_columns(references_table)
      end
    end

    # Helper method to get primary key columns for a referenced table
    # Looks up the referenced table in the schema and returns its primary key column(s)
    # - **@param** table_name [Symbol] The name of the referenced table
    # - **@return** [Array(Symbol)] The primary key column names
    # - **@raise** [CQL::Error] If the referenced table is not found
    #
    # **Example**
    # ```
    # primary_key_columns(:users) # => [:id]
    # ```
    private def primary_key_columns(table_name : Symbol) : Array(Symbol)
      # Look up the referenced table in the schema
      referenced_table = @schema.tables[table_name]?

      unless referenced_table
        # If table not found in schema, default to [:id] for forward compatibility
        # This allows references to tables not yet defined in the schema
        Log.warn { "Referenced table '#{table_name}' not found in schema, assuming primary key is 'id'" }
        return [:id]
      end

      referenced_table.composite_primary_key || [referenced_table.primary_key.try(&.name) || :id]
    end

    # Adds a new primary key column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** type [T.class] the data type of the column (default: Int32)
    # - **@param** auto_increment [Bool] whether the column should auto increment (default: true)
    # - **@return** [PrimaryKey(T)] the new primary key column
    #
    # **Example** Adding a new primary key column
    #
    # ```
    # schema.table :tags do
    #   primary :id, Int64
    # end
    #
    # schema.table :countries do
    #   primary :id, Int32, auto_increment: false
    # end
    # ```
    def primary(
      name : Symbol,
      type : T.class = Int32,
      auto_increment : Bool = T != UUID,
      sql_type : SQLType? = nil,
    ) forall T
      if key = @composite_primary_key
        raise ArgumentError.new("Table #{@table_name} already has the primary key (#{key.join(", ")}): a table has one primary key")
      end
      primary = PrimaryKey(T).new(name: name, auto_increment: auto_increment, sql_type: sql_type)
      primary.table = self
      @primary = primary
      @columns[name] = @primary
      @primary
    end

    # The declared primary key, or nil. Unlike `primary`, reading it never changes the table.
    def primary_key : BaseColumn?
      @columns.each_value.find(&.is_a?(PrimaryKey))
    end

    # The columns of a primary key declared over several columns, in key order, or nil.
    getter composite_primary_key : Array(Symbol)? = nil

    # The primary key's columns in key order: the `primary` column, or those of a composite key; empty when the
    # table has none.
    def primary_key_columns : Array(BaseColumn)
      if names = @composite_primary_key
        names.compact_map { |name| @columns[name]? }
      else
        primary_key.try { |key| [key] } || [] of BaseColumn
      end
    end

    # :nodoc:
    # The declaration follows a renamed or dropped column; the table's own builder calls `primary_key`.
    def composite_primary_key=(@composite_primary_key : Array(Symbol)?)
    end

    # Declares a primary key over several columns, in the order given: `PRIMARY KEY (order_id, line)`.
    # Write it after the columns it names. They are declared as usual and become required, as a primary
    # key's columns are in every database. A table has this or `primary`, not both; none of the columns
    # is generated by the database.
    #
    # **Example**
    #
    # ```
    # schema.table :order_lines do
    #   bigint :order_id
    #   integer :line
    #   text :sku
    #   primary_key [:order_id, :line]
    # end
    # ```
    def primary_key(columns : Array(Symbol)) : Array(Symbol)
      if columns.size < 2
        raise ArgumentError.new("A primary key of one column is declared with primary: primary #{columns.first?.inspect}, Type")
      end
      raise ArgumentError.new("The primary key of #{@table_name} names a column twice: #{columns.join(", ")}") unless columns.uniq.size == columns.size
      if existing = composite_primary_key.try(&.join(", ")) || primary_key.try(&.name)
        raise ArgumentError.new("Table #{@table_name} already has the primary key (#{existing}): a table has one primary key")
      end

      columns.each do |name|
        column = fetch_column(name)
        @columns[name] = column.with_null(false) if column.null?
      end
      columns_changed!
      @composite_primary_key = columns.dup
    end

    # A bare `primary` in a table block declares the default `id` (Int32) key; once a key
    # is declared it returns that key. Query building uses `primary_key`, which never declares one.
    def primary : BaseColumn
      primary_key || primary(:id, Int32)
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** type [T.class] the data type of the column
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** size [Int32, nil] the size of the column (default: nil)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # column :email, String
    # ```
    def column(
      name : Symbol,
      type : T.class,
      as as_name : String? = nil,
      null : Bool = false,
      default : DB::Any = nil,
      unique : Bool = false,
      size : Int32? = nil,
      index : Bool = false,
      sql_type : SQLType? = nil,
    ) forall T
      col = Column(T).new(name, as_name, null, default, unique, size, sql_type: sql_type)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :people do
    #   integer :age
    #   integer :score, as: "points", null: true, default: 0, index: true
    # end
    # ```
    def integer(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = Column(Int32).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :pages do
    #   bigint :views
    #   bigint :external_id, null: true, unique: true, index: true
    # end
    # ```
    def bigint(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = Column(Int64).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :products do
    #   float :rating
    #   float :weight, null: true, default: 0.0
    # end
    # ```
    def float(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = Column(Float32).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :places do
    #   double :latitude
    #   double :longitude, null: true, default: 0.0
    # end
    # ```
    def double(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = Column(Float64).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new REAL column to the table (SQLite floating point type).
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :products do
    #   real :price
    #   real :discount, null: true, default: 0.0
    # end
    # ```
    def real(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = Column(Float64).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new `String` column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** size [Int32, nil] the declared length, `VARCHAR(size)` (default: nil)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :profiles do
    #   text :title
    #   text :bio, null: true, default: ""
    # end
    # ```
    def text(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, size : Int32? = nil, index : Bool = false, sql_type : SQLType? = nil)
      col = Column(String).new(name, as_name, null, default, unique, size, sql_type: sql_type)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    def varchar(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, size : Int32? = nil, index : Bool = false)
      col = Column(String).new(name, as_name, null, default, unique, size)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :accounts do
    #   boolean :active
    #   boolean :admin, default: false, index: true
    # end
    # ```
    def boolean(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = Column(Bool).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :events do
    #   timestamp :starts_at
    #   timestamp :cancelled_at, null: true, index: true
    # end
    # ```
    def timestamp(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false, sql_type : SQLType? = nil)
      col = Column(Time).new(name, as_name, null, default, unique, sql_type: sql_type)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a timestamp kept with its time zone: `TIMESTAMPTZ` on PostgreSQL and CockroachDB. MySQL and
    # SQLite have one timestamp type and declare that. Same as `timestamp ..., zone: true`.
    #
    # **Example**
    #
    # ```
    # schema.table :sessions do
    #   timestamptz :seen_at
    #   timestamptz :expires_at, precision: 0, null: true
    # end
    # ```
    def timestamptz(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      timestamp(name, as_name, null, default, unique, index).tap(&.zone=(true))
    end

    # Adds a time of day without a date (`TIME`). Its values are text such as `"09:30:00"`.
    #
    # **Example**
    #
    # ```
    # schema.table :shops do
    #   time :opens_at
    #   time :closes_at, precision: 0, null: true
    # end
    # ```
    def time(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = TimeOfDayColumn(String).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a column held to a fixed list of strings: `ENUM(...)` on MySQL; elsewhere a string column and a
    # check constraint named `chk_<table>_<column>_values` (pass `check_name:` when that is longer than
    # the database allows). The values are written as escaped literals. (`enum` is a Crystal keyword,
    # hence the name.)
    #
    # With `type:` instead of `values:` the column is of an enum type the database already holds
    # (`create_enum :mood, ...` in a migration; PostgreSQL and CockroachDB): `enum_column :mood, type: :mood`.
    #
    # **Example**
    #
    # ```
    # schema.table :posts do
    #   enum_column :status, values: %w[draft live], default: "draft"
    # end
    # ```
    def enum_column(name : Symbol, values : Array(String)? = nil, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil,
                    unique : Bool = false, index : Bool = false, check_name : (String | Symbol)? = nil,
                    type : (String | Symbol)? = nil, array : Bool = false)
      unless values.nil? ^ type.nil?
        raise ArgumentError.new("enum_column #{name} takes values: (the column keeps the list) or type: (an enum type keeps it), one of them")
      end
      raise ArgumentError.new("enum_column #{name}: array: needs type:, an array of an enum type") if array && type.nil?
      raise ArgumentError.new("enum_column #{name}: check_name: names the check of values:, and type: writes none") if check_name && type
      col = EnumColumn(String).new(name, as_name, null, default, unique)
      # Both setters validate, and run before the table holds the column.
      type ? (col.enum_type = type) : (col.values = values.not_nil!)
      col.array = array
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      return col if type
      dialect = schema.adapter.dialect
      # Named as the column's definition names it, so the check finds the column whatever its case.
      checked = schema.quote_identifiers ? dialect.quote_identifier(name.to_s) : name.to_s
      dialect.enum_check(checked, col.values).try do |condition|
        check(condition, name: check_name || "chk_#{table_name}_#{name}_values")
      end
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :employees do
    #   date :birthday
    #   date :hired_on, null: true
    # end
    # ```
    def date(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = DateColumn(Date).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new JSON column (`JSON::Any`) to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :accounts do
    #   json :metadata
    #   json :settings, null: true
    # end
    # ```
    def json(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = Column(JSON::Any).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :subscriptions do
    #   interval :duration
    #   interval :grace_period, null: true
    # end
    # ```
    def interval(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = Column(Time::Span).new(name, as_name, null, default, unique)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    # - **@param** name [Symbol] the name of the column to be added
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any, nil] the default value for the column (default: nil)
    # - **@param** unique [Bool] whether the column should have a unique constraint (default: false)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new column
    #
    # **Example** Adding a new column with default options
    #
    # ```
    # schema.table :attachments do
    #   blob :data
    #   blob :thumbnail, null: true
    # end
    # ```
    def blob(name : Symbol, as as_name : String? = nil, null : Bool = false, default : DB::Any = nil, unique : Bool = false, size : Int32? = nil, index : Bool = false)
      col = Column(Slice(UInt8)).new(name, as_name, null, default, unique, size)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a lock_version column for optimistic locking.
    # Lock version is used to prevent race conditions when multiple users are updating the same record.
    # It is a counter that is incremented each time the record is updated.
    # If the record is updated by another user, the lock version will be different and the update will fail.
    # The user will then need to retry the operation.
    #
    # - **@param** name [Symbol] the name of the column to be added (default: :version)
    # - **@param** as [String, nil] an optional alias for the column
    # - **@param** null [Bool] whether the column allows null values (default: false)
    # - **@param** default [DB::Any] the default value for the column (default: 1)
    # - **@param** index [Bool] whether the column should be indexed (default: false)
    # - **@return** [Column] the new version column
    #
    # **Example** Adding a version column for optimistic locking
    #
    # ```
    # lock_version :version
    # ```
    def lock_version(name : Symbol = :version, as as_name : String? = nil, null : Bool = false, default : DB::Any = 1, index : Bool = false)
      col = Column(Int32).new(name, as_name, null, default, false, nil, nil, true)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name]) : nil
      col
    end

    # Returns all columns in the table that are marked as version columns
    # - **@return** [Array(Column)] an array of version columns
    def version_columns
      @columns.values.select(&.version_number?)
    end

    # :nodoc:
    # Whether the database computes the column *name*, so that no statement writes it.
    def generated_column?(name : Symbol) : Bool
      !@columns[name]?.try(&.generated).nil?
    end

    # Adds an exact decimal column: `NUMERIC(precision, scale)` (`DECIMAL` on MySQL). Without `precision:`
    # the database's own default applies: unbounded on PostgreSQL, `DECIMAL(10, 0)` on MySQL. SQLite keeps
    # 15 significant digits exactly. Query values are decimal text (`"19.99"`); a model reads the column as
    # `BigDecimal` with `require "cql/decimal"`.
    #
    # **Example**
    #
    # ```
    # schema.table :products do
    #   decimal :price, precision: 10, scale: 2
    #   decimal :discount, precision: 5, scale: 4, null: true, default: 0
    # end
    # ```
    def decimal(name : Symbol, precision : Int32? = nil, scale : Int32? = nil, as as_name : String? = nil, null : Bool = false,
                default : DB::Any = nil, unique : Bool = false, index : Bool = false)
      col = DecimalColumn(String).new(name, as_name, null, default, unique).decimal(precision, scale)
      col.table = self
      @columns[name] = col
      col.index = index ? add_index(columns: [name], unique: unique) : nil
      col
    end

    # Adds a new column to the table.
    #
    # **Example** Adding timestamps to the table
    #
    # ```
    # timestamps
    # ```
    def timestamps(sql_type : SQLType? = nil)
      # Get the dialect-specific timestamp function string from the schema
      timestamp_default_value = @schema.dialect.current_timestamp
      timestamp(name: :created_at, default: timestamp_default_value, sql_type: sql_type)
      timestamp(name: :updated_at, default: timestamp_default_value, sql_type: sql_type)
    end

    # Declares an index that `create!` and `Schema#build` create after the table.
    # Declaring an index with the same name again replaces the earlier one.
    # `index` is the same method under the name used in a table block.
    # - **@param** columns [Symbol | Array(Symbol)] the column or columns to be indexed
    # - **@param** unique [Bool] whether the index should be unique (default: false)
    # - **@param** name [String, Symbol, nil] the index name (default: `idx_<table>_<columns>`)
    # - **@return** [Index] the new index
    #
    # **Example** Adding a new index
    #
    # ```
    # schema.table :accounts do
    #   column :email, String
    #   column :username, String
    #   index :email, unique: true
    #   index [:email, :username], unique: true, name: "idx_accounts_login"
    # end
    # ```
    #
    # `where:` makes the index partial and a `String` among the columns is an expression; both are SQL
    # you write and go into the statement as they are, so never build them from input. An index on an
    # expression needs a `name:`. MySQL has no partial indexes and raises `CQL::MySqlUnsupportedFeatureError`.
    #
    # ```
    # schema.table :accounts do
    #   column :email, String
    #   column :deleted_at, Time, null: true
    #   index :email, unique: true, where: "deleted_at IS NULL"
    #   index "lower(email)", name: "idx_accounts_lower_email"
    # end
    # ```
    def add_index(columns : Symbol | String | Array, unique : Bool = false, name : (String | Symbol)? = nil, where : String? = nil) : Index
      index = Index.new(self, [columns].flatten, unique, name.try(&.to_s), where)
      @indexes.reject! { |existing| existing.index_name == index.index_name }
      @indexes << index
      index
    end

    # :ditto:
    def index(columns : Symbol | String | Array, unique : Bool = false, name : (String | Symbol)? = nil, where : String? = nil) : Index
      add_index(columns, unique, name, where)
    end

    # Adds a UNIQUE constraint to the table.
    # - **@param** columns [Symbol | Array(Symbol)] The column(s) to include in the constraint.
    # - **@param** name [String, Symbol, nil] Optional name for the constraint.
    # - **@return** [UniqueConstraint] The created unique constraint object.
    #
    # **Example**
    # ```
    # schema.table :people do
    #   column :first_name, String
    #   column :last_name, String
    #   column :email, String
    #   unique :email
    #   unique [:first_name, :last_name], name: "uk_person_name"
    # end
    # ```
    def unique(columns : Symbol | Array(Symbol), name : (String | Symbol)? = nil) : UniqueConstraint
      constraint = UniqueConstraint.new([columns].flatten, name.try(&.to_s))
      @unique_constraints << constraint
      constraint
    end

    @[Deprecated("Use `unique` instead")]
    def unique_constraint(columns : Array(Symbol), name : String? = nil) : UniqueConstraint
      unique(columns, name)
    end

    # Declares this table sharded by *column* (`Schema#shard_by`), declared before this call: on a
    # `CQL::ShardedSource`, its statements run on the shard *strategy* gives for the key they filter by or insert.
    #
    # ```
    # schema.table :orders do
    #   primary :id, Int64
    #   bigint :tenant_id
    #   shard_by :tenant_id, CQL::Sharding::Hash.new(%i[s0 s1])
    # end
    # ```
    def shard_by(column : Symbol, strategy : Sharding::Strategy) : Nil
      fetch_column(column)
      @schema.register_shard_key(@table_name, column, strategy)
    end

    # Adds a CHECK constraint to the table.
    # - **@param** condition [String] The SQL condition for the check constraint.
    # - **@param** name [String, Symbol, nil] Optional name for the constraint.
    # - **@return** [CheckConstraint] The created check constraint object.
    #
    # **Example**
    # ```
    # schema.table :products do
    #   column :price, Float64
    #   column :email, String
    #   check "price > 0"
    #   check "email LIKE '%@%'", name: "chk_email_format"
    # end
    # ```
    def check(condition : String, name : (String | Symbol)? = nil) : CheckConstraint
      constraint = CheckConstraint.new(condition, name.try(&.to_s))
      @check_constraints << constraint
      constraint
    end

    @[Deprecated("Use `check` instead")]
    def check_constraint(condition : String, name : String? = nil) : CheckConstraint
      check(condition, name)
    end

    # Generates the SQL to create the table.
    # Includes column definitions and foreign key constraints.
    def create_sql
      Expression::CreateTable.new(self).accept(schema.new_generator).to_s
    end

    # Generates one `CREATE INDEX` statement per declared index, skipped when the index already
    # exists (except on MySQL, which has no `IF NOT EXISTS` for indexes).
    def create_index_sqls(generator : Expression::Generator = schema.new_generator) : Array(String)
      indexes.map { |index| Expression::CreateIndex.new(index, if_not_exists: true).accept(generator) }
    end

    # The statements that create the table and its indexes, in execution order.
    def create_statements : Array(String)
      [create_sql].concat(create_index_sqls).concat(comment_sqls)
    end

    # The table's comment, then one statement per commented column, on the dialects that set comments
    # apart from the definition.
    private def comment_sqls : Array(String)
      generator = schema.new_generator
      commented = columns.each_value.select(&.comment)
      statements = commented.map { |column| Expression::CommentOnColumn.new(self, column, column.comment).accept(generator) }.to_a
      @comment.try { |text| statements.unshift(Expression::CommentOnTable.new(self, text).accept(generator)) }
      statements.reject(&.empty?)
    end

    # Generates the SQL to drop the table.
    # - **@return** [String] the SQL query
    #
    # **Example**
    #
    # ```
    # schema.users.drop_sql # => "DROP TABLE IF EXISTS users"
    # ```
    def drop_sql
      Expression::DropTable.new(self).accept(schema.new_generator).to_s
    end

    # Generates the SQL to truncate the table (`DELETE FROM` on SQLite, which has no `TRUNCATE`).
    # - **@return** [String] the SQL query
    #
    # **Example**
    #
    # ```
    # schema.users.truncate_sql # => "DELETE FROM users"
    # ```
    def truncate_sql
      Expression::TruncateTable.new(self).accept(schema.new_generator).to_s
    end

    # Creates the table in the database. Goes through `Schema#ddl_transaction`.
    # - **@return** [Nil]
    #
    # **Example**
    #
    # ```
    # schema.users.create!
    # ```
    def create!
      schema.ddl_transaction do
        schema.tables[table_name] ||= self
        Log.debug { "Creating table #{table_name}" }
        create_statements.each { |sql| schema.exec sql }
      end
    end

    # Drops the table from the database. Goes through `Schema#ddl_transaction`.
    # - **@return** [Nil]
    #
    # **Example**
    #
    # ```
    # schema.users.drop!
    # ```
    def drop!
      Log.debug { "Dropping table #{table_name}" }
      schema.ddl_transaction { schema.exec "#{drop_sql};" }
    end

    # Truncates the table in the database. Goes through `Schema#ddl_transaction`.
    # - **@return** [Nil]
    #
    # **Example**
    # ```
    # schema.users.truncate!
    # ```
    def truncate!
      Log.debug { "Truncating table #{table_name}" }
      schema.ddl_transaction { schema.exec "#{truncate_sql};" }
    end

    # Gets table expression for Sql query generation
    # - **@return** [Expression::Table] the table expression
    #
    # **Example**
    #
    # ```
    # schema.users.expression
    # ```
    def expression
      Expression::Table.new(self)
    end

    # The declared column *name*. Raises `CQL::UnknownColumnError`, which names the declared columns and
    # the closest one, when there is none; `columns[name]?` answers nil instead.
    def fetch_column(name : Symbol) : BaseColumn
      columns[name]? || raise unknown_column(name)
    end

    # :nodoc:
    def unknown_column(name : Symbol | String) : UnknownColumnError
      UnknownColumnError.new(name.to_s, table_name.to_s, columns.keys.map(&.to_s), advice: unknown_column_advice)
    end

    # :nodoc:
    def unknown_column_advice : String
      UnknownColumnError::DECLARE
    end

    macro method_missing(call)
      def {{call.id}}
        fetch_column(:{{call.id}})
      end
    end
  end
end
