require "digest/sha256"
require "./alter_table/declaration"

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

    # *reverting* is set by a migration that records its `change` to roll it back: the table is then
    # declared as the migration left it, so `rename_column` also takes a column already under its new name.
    def initialize(@table : CQL::Table, @schema : CQL::Schema, @reverting : Bool = false)
      @declaration = Declaration.new(@table)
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
    # - **@param** sql_type [Symbol, nil] `:text`, `:timestamptz` or `:date`, when the Crystal type does not say it
    # - **@param** collation [String, Symbol, nil] the collation a String column compares and sorts by
    # - **@param** comment [String, nil] a comment kept with the column (PostgreSQL, CockroachDB, MySQL)
    # - **@param** precision [Int32, nil] the fractional seconds digits of a timestamp, 0 to 6
    #
    # **Example**  Adding new columns
    # ```
    # schema.alter :users do
    #   add_column :phone, String
    #   add_column :score, Int32, null: false, default: 0, index: true
    #   add_column :seen_at, Time, precision: 6, comment: "last request"
    #   add_column :due_on, CQL::Date, sql_type: :date # without it a timestamp: CQL::Date is Time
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
      collation : (String | Symbol)? = nil,
      comment : String? = nil,
      precision : Int32? = nil,
      array : Bool = false,
      zone : Bool = false,
      enum_type : (String | Symbol)? = nil,
      generated : String? = nil,
      stored : Bool = true,
    ) forall T
      refuse_stored_alone!(name, generated, stored)
      # A marker type is told apart here, not by an overload: the compiler picks this method for
      # `CQL::Decimal` and `CQL::TimeOfDay` whenever the call names none of the other overload's own options.
      {% if T == CQL::TimeOfDay %}
        refuse_string_and_zone_options!("time of day", name, size, sql_type, collation, zone, enum_type)
        return add_time_of_day(name, as_name, null, default, unique, index, comment, precision, array, generated, stored)
      {% elsif T == CQL::Decimal %}
        refuse_string_and_zone_options!("decimal", name, size, sql_type, collation, zone, enum_type)
        return add_column(name, type, as_name, null, default, unique, index, comment, precision, scale: nil, array: array, generated: generated, stored: stored)
      {% end %}
      new_column = plain_or_enum_typed(T, name, as_name, null, default, unique, size, sql_type, enum_type, collation, precision, zone)
      new_column.table = @table
      new_column.collation, new_column.comment, new_column.precision = collation, comment, precision
      new_column.array, new_column.zone = array, zone
      generated.try { |expression| new_column.generate(expression, stored) }
      change Expression::AddColumn.new(new_column)
      comment_on(new_column, comment, previous: nil) if comment
      add_column_index(@table.columns[name], unique) if index
    end

    # Adds an exact decimal column, as `decimal` declares it in a table block.
    #
    # **Example**
    # ```
    # schema.alter :products do
    #   add_column :price, CQL::Decimal, precision: 10, scale: 2, null: false, default: 0
    # end
    # ```
    def add_column(
      name : Symbol,
      type : CQL::Decimal.class,
      as as_name : String? = nil,
      null : Bool = true,
      default : DB::Any = nil,
      unique : Bool = false,
      index : Bool = false,
      comment : String? = nil,
      precision : Int32? = nil,
      scale : Int32? = nil,
      array : Bool = false,
      generated : String? = nil,
      stored : Bool = true,
    )
      refuse_stored_alone!(name, generated, stored)
      new_column = DecimalColumn(String).new(name, as_name, null, default, unique).decimal(precision, scale)
      new_column.table = @table
      new_column.comment, new_column.array = comment, array
      generated.try { |expression| new_column.generate(expression, stored) }
      change Expression::AddColumn.new(new_column)
      comment_on(new_column, comment, previous: nil) if comment
      add_column_index(@table.columns[name], unique) if index
    end

    # `add_column :opens_at, CQL::TimeOfDay`: a time of day, as `time` declares it in a table block.
    private def add_time_of_day(name, as_name, null, default, unique, index, comment, precision, array, generated, stored) : Nil
      new_column = time_of_day(@table, name, as_name, null, default, unique, comment, precision, array)
      generated.try { |expression| new_column.generate(expression, stored) }
      change Expression::AddColumn.new(new_column)
      comment_on(new_column, comment, previous: nil) if comment
      add_column_index(@table.columns[name], unique) if index
    end

    private def remove_time_of_day(name, as_name, null, default, unique, index, comment, precision, array, generated, stored) : Nil
      removed = time_of_day(as_declared, name, as_name, null, default, unique, comment, precision, array)
      generated.try { |expression| removed.generate(expression, stored) }
      remove_index(name, unique: unique) if index
      comment_on(removed, nil, previous: comment) if comment
      drop_column_action(name, Expression::AddColumn.new(removed))
    end

    # The column `add_column` adds: with `enum_type:`, a String column of that enum type.
    private def plain_or_enum_typed(type : T.class, name : Symbol, as_name, null, default, unique, size, sql_type, enum_type,
                                    collation, precision, zone : Bool) : Column(T) forall T
      return Column(T).new(name, as_name, null, default, unique, size, sql_type: sql_type) unless enum_type
      raise ArgumentError.new("enum_type: applies to a String column, and #{name} is #{T}") unless T == String
      if size || sql_type || collation || precision || zone
        raise ArgumentError.new("size:, sql_type:, collation:, precision: and zone: do not apply to #{name}, a column of the enum type #{enum_type}")
      end
      EnumColumn(T).new(name, as_name, null, default, unique).tap(&.enum_type=(enum_type))
    end

    # `stored: false` says how a generated column is kept: without `generated:` it would be dropped silently.
    private def refuse_stored_alone!(name : Symbol, generated : String?, stored : Bool) : Nil
      raise ArgumentError.new("stored: belongs to generated:, and #{name} has no expression") unless stored || generated
    end

    # The options of the general `add_column` that mean nothing for a time of day or a decimal.
    private def refuse_string_and_zone_options!(kind : String, name : Symbol, size, sql_type, collation, zone : Bool, enum_type = nil) : Nil
      raise ArgumentError.new("enum_type: applies to a String column, and #{name} is a #{kind}") if enum_type
      return unless size || sql_type || collation || zone
      raise ArgumentError.new("size:, sql_type:, collation: and zone: do not apply to the #{kind} #{name}")
    end

    private def time_of_day(table : Table, name, as_name, null, default, unique, comment, precision, array) : TimeOfDayColumn(String)
      column = TimeOfDayColumn(String).new(name, as_name, null, default, unique)
      column.table = table
      column.comment, column.precision, column.array = comment, precision, array
      column
    end

    # Queues the statement that sets a column's comment; it is empty where the dialect keeps the comment
    # in the column's definition or keeps none.
    private def comment_on(column : BaseColumn, comment : String?, previous : String?) : Nil
      @statements << Expression::CommentOnColumn.new(as_declared, column, comment, previous)
    end

    # Adds a column that points at another table, with its index and its foreign key: `references` of a
    # table block, on an existing table. The column is `<name>_id` and the table the plural of *name*;
    # `column:` and `to:` name them when the regular plural is wrong. SQLite cannot add a foreign key
    # to an existing table and raises `CQL::SQLiteUnsupportedFeatureError`: pass `foreign_key: false` there.
    # `deferrable: :deferred` (or `:immediate`) makes the key deferrable, as on `add_foreign_key`.
    #
    # **Example**
    # ```
    # schema.alter :comments do
    #   add_reference :post, on_delete: :cascade
    #   add_reference :author, to: :users
    # end
    # ```
    #
    # Options: `type` (default `Int64`), `null` (default true, as for `add_column`), `index` (default
    # true), `foreign_key` (default true), `on_delete`, `on_update`, `deferrable`.
    #
    # `polymorphic: true` adds `<name>_id`, `<name>_type` and one index on the pair, and no foreign key.
    macro add_reference(name, *, to = nil, column = nil, polymorphic = false, **options)
      ::CQL::Inflector.reference(
        add_reference_column, add_polymorphic_reference, {{ name }},
        to: {{ to }}, column: {{ column }}, polymorphic: {{ polymorphic }}, {{ options.double_splat }}
      )
    end

    # Removes what `add_reference` adds: the foreign key, the index, then the column. It takes the
    # arguments `add_reference` takes, which say what the reference was, so the change can be reversed.
    # SQLite cannot drop a foreign key and raises `CQL::SQLiteUnsupportedFeatureError`: pass
    # `foreign_key: false` there, for a reference that was added without one.
    #
    # **Example**
    # ```
    # schema.alter :comments do
    #   remove_reference :post, on_delete: :cascade
    #   remove_reference :commentable, polymorphic: true
    # end
    # ```
    macro remove_reference(name, *, to = nil, column = nil, polymorphic = false, **options)
      ::CQL::Inflector.reference(
        remove_reference_column, remove_polymorphic_reference, {{ name }},
        to: {{ to }}, column: {{ column }}, polymorphic: {{ polymorphic }}, {{ options.double_splat }}
      )
    end

    # What `add_reference` adds, with both names written out.
    def add_reference_column(
      name : Symbol,
      references references_table : Symbol,
      type : T.class = Int64,
      null : Bool = true,
      index : Bool = true,
      foreign_key constrained : Bool = true,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
      comment : String? = nil,
      deferrable : Symbol? = nil,
    ) forall T
      Table.refuse_deferrable_without_key!(deferrable, constrained)
      add_column(name, type, null: null, index: index, comment: comment)
      add_foreign_key(name, references: references_table, on_delete: on_delete, on_update: on_update, deferrable: deferrable) if constrained
    end

    # What `remove_reference` removes, with both names written out.
    def remove_reference_column(
      name : Symbol,
      references references_table : Symbol,
      type : T.class = Int64,
      null : Bool = true,
      index : Bool = true,
      foreign_key constrained : Bool = true,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
      comment : String? = nil,
      deferrable : Symbol? = nil,
    ) forall T
      Table.refuse_deferrable_without_key!(deferrable, constrained)
      remove_foreign_key(columns: name, references: references_table, on_delete: on_delete, on_update: on_update, deferrable: deferrable) if constrained
      remove_column(name, type, null: null, index: index, comment: comment)
    end

    # What `add_reference ..., polymorphic: true` adds, with both columns written out.
    def add_polymorphic_reference(
      id_column : Symbol,
      type_column : Symbol,
      type : T.class = Int64,
      null : Bool = true,
      index : Bool = true,
      foreign_key constrained : Bool = false,
    ) forall T
      Table.refuse_polymorphic_key! if constrained
      add_column(id_column, type, null: null)
      add_column(type_column, String, null: null)
      add_index([type_column, id_column]) if index
    end

    # What `remove_reference ..., polymorphic: true` removes, with both columns written out.
    def remove_polymorphic_reference(
      id_column : Symbol,
      type_column : Symbol,
      type : T.class = Int64,
      null : Bool = true,
      index : Bool = true,
      foreign_key constrained : Bool = false,
    ) forall T
      Table.refuse_polymorphic_key! if constrained
      remove_index([type_column, id_column]) if index
      remove_column(type_column, String, null: null)
      remove_column(id_column, type, null: null)
    end

    # Adds `created_at` and `updated_at`, filled with the current time, as `timestamps` declares them in
    # a table block. SQLite cannot add a column whose default is the current time and raises
    # `CQL::SQLiteUnsupportedFeatureError`, which says what to write instead. `precision:` is the
    # fractional seconds digits both keep.
    #
    # **Example**
    # ```
    # schema.alter :posts do
    #   add_timestamps
    # end
    # ```
    def add_timestamps(null : Bool = false, precision : Int32? = nil)
      add_column(:created_at, Time, null: null, default: "CURRENT_TIMESTAMP", precision: precision)
      add_column(:updated_at, Time, null: null, default: "CURRENT_TIMESTAMP", precision: precision)
    end

    # Removes `created_at` and `updated_at`. `null:` and `precision:` say what they were, as
    # `add_timestamps` takes them, so the change can be reversed.
    #
    # **Example**
    # ```
    # schema.alter :posts do
    #   remove_timestamps
    # end
    # ```
    def remove_timestamps(null : Bool = false, precision : Int32? = nil)
      remove_column(:updated_at, Time, null: null, default: "CURRENT_TIMESTAMP", precision: precision)
      remove_column(:created_at, Time, null: null, default: "CURRENT_TIMESTAMP", precision: precision)
    end

    # Like `add_index`, the index is created but not recorded in the table's declared indexes.
    private def add_column_index(column : BaseColumn, unique : Bool) : Nil
      column_index = Index.new(as_declared, [column.name], unique)
      column.index = column_index
      @statements << Expression::CreateIndex.new(column_index)
    end

    # Removes a column from the table. The column need not be declared in the schema: the database
    # reports a column it does not have. Written this way the change has no inverse: give the column's
    # type and options (the next overload) to make it reversible.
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
      drop_column_action(column, nil)
    end

    # Removes a column and says what it was, with the arguments `add_column` takes, so the change can be
    # reversed. The type and options are not compared with the database: they are what the inverse adds.
    # With `index: true` the column's index (`idx_<table>_<column>`) is dropped first and created again by
    # the inverse.
    #
    # **Example**  Removing a column reversibly
    # ```
    # schema.alter :users do
    #   remove_column :age, Int32, null: true
    # end
    # ```
    def remove_column(
      name : Symbol,
      type : T.class,
      as as_name : String? = nil,
      null : Bool = true,
      default : DB::Any = nil,
      unique : Bool = false,
      size : Int32? = nil,
      index : Bool = false,
      sql_type : SQLType? = nil,
      collation : (String | Symbol)? = nil,
      comment : String? = nil,
      precision : Int32? = nil,
      array : Bool = false,
      zone : Bool = false,
      enum_type : (String | Symbol)? = nil,
      generated : String? = nil,
      stored : Bool = true,
    ) forall T
      refuse_stored_alone!(name, generated, stored)
      {% if T == CQL::TimeOfDay %}
        refuse_string_and_zone_options!("time of day", name, size, sql_type, collation, zone, enum_type)
        return remove_time_of_day(name, as_name, null, default, unique, index, comment, precision, array, generated, stored)
      {% elsif T == CQL::Decimal %}
        refuse_string_and_zone_options!("decimal", name, size, sql_type, collation, zone, enum_type)
        return remove_column(name, type, as_name, null, default, unique, index, comment, precision, scale: nil, array: array, generated: generated, stored: stored)
      {% end %}
      removed = plain_or_enum_typed(T, name, as_name, null, default, unique, size, sql_type, enum_type, collation, precision, zone)
      removed.table = as_declared
      removed.collation, removed.comment, removed.precision = collation, comment, precision
      removed.array, removed.zone = array, zone
      generated.try { |expression| removed.generate(expression, stored) }
      remove_index(name, unique: unique) if index
      # Clearing the comment first gives the inverse the statement that sets it again after the column is back.
      comment_on(removed, nil, previous: comment) if comment
      drop_column_action(name, Expression::AddColumn.new(removed))
    end

    # Removes a decimal column and says what it was, so the change can be reversed.
    def remove_column(
      name : Symbol,
      type : CQL::Decimal.class,
      as as_name : String? = nil,
      null : Bool = true,
      default : DB::Any = nil,
      unique : Bool = false,
      index : Bool = false,
      comment : String? = nil,
      precision : Int32? = nil,
      scale : Int32? = nil,
      array : Bool = false,
      generated : String? = nil,
      stored : Bool = true,
    )
      refuse_stored_alone!(name, generated, stored)
      removed = DecimalColumn(String).new(name, as_name, null, default, unique).decimal(precision, scale)
      removed.table = as_declared
      removed.comment, removed.array = comment, array
      generated.try { |expression| removed.generate(expression, stored) }
      remove_index(name, unique: unique) if index
      comment_on(removed, nil, previous: comment) if comment
      drop_column_action(name, Expression::AddColumn.new(removed))
    end

    # :ditto:
    def remove_column(name : Symbol, type : T.class, *, sql_type : Symbol, **options) forall T
      remove_column(name, type, **options, sql_type: SQLType.parse(sql_type.to_s))
    end

    private def drop_column_action(column : Symbol, undo : Expression::AddColumn?) : Nil
      change Expression::DropColumn.new(column.to_s, undo)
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
      column = @table.columns[old_name]? || renamed_already(old_name, new_name) ||
               raise CQL::Error.new("#{@table.table_name} has no column #{old_name} to rename#{rollback_hint}")
      column.table = @table
      renamed = column.dup
      renamed.name = new_name
      change Expression::RenameColumn.new(on_declared(column), new_name.to_s, on_declared(renamed))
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
      retype(name, type, sql_type) { |changed| Expression::ChangeColumn.new(changed, type) }
    end

    # Changes the type of a column and says which type it had (`from:`), so the change can be reversed.
    # `from_size:` and `from_sql_type:` are the size and the verbatim SQL type it had, when it had one.
    #
    # **Example**  Changing a type reversibly
    # ```
    # schema.alter :users do
    #   change_column :age, Int64, from: Int32
    # end
    # ```
    def change_column(
      name : Symbol,
      type : T.class,
      sql_type : SQLType? = nil,
      *,
      from previous_type : U.class,
      from_size : Int32? = nil,
      from_sql_type : (SQLType | Symbol)? = nil,
    ) forall T, U
      previous = redeclared(name, previous_type, from_size)
      previous.sql_type = from_sql_type.is_a?(Symbol) ? SQLType.parse(from_sql_type.to_s) : from_sql_type
      previous.table = as_declared
      retype(name, type, sql_type) { |changed| Expression::ChangeColumn.new(changed, type, previous, previous_type) }
    end

    private def retype(name : Symbol, type : T.class, sql_type : SQLType?, & : BaseColumn -> Expression::ChangeColumn) : Nil forall T
      new_column = redeclared(name, type)
      new_column.sql_type = sql_type
      forget_time_options!(new_column) if new_column.date?
      change yield on_declared(new_column)
    end

    # Takes a timestamp's precision and zone, which a date has not, from a column that becomes one. Its default
    # stays, and the current time is none for a date, whose default is a literal.
    private def forget_time_options!(column : BaseColumn) : Nil
      column.precision, column.zone = nil, false
      default = column.default.as?(String)
      return unless default && (default.upcase == "CURRENT_TIMESTAMP" || default == @schema.adapter.dialect.current_timestamp)
      raise ArgumentError.new("#{column.name} defaults to the current time, which a date column cannot: " \
                              "take the default away first, with change_default #{column.name.inspect}, to: nil")
    end

    # While reverting, the column a rollback finds under *new_name*, as it was called before.
    private def renamed_already(old_name : Symbol, new_name : Symbol) : BaseColumn?
      return unless @reverting
      @table.columns[new_name]?.try do |column|
        previous = column.dup
        previous.name = old_name
        previous
      end
    end

    private def rollback_hint : String
      return "" unless @reverting
      ". A rollback, and a revert, read the schema as the changes left it, and cannot find what a later change " \
      "of the same migration renames or removes: split the migration, or define up and down"
    end

    # A copy of *column* tied to the table under its current name, so an inverse built later names the
    # table as it was at this point of the block.
    private def on_declared(column : BaseColumn) : BaseColumn
      copy = column.dup
      copy.table = as_declared
      copy
    end

    # *name* declared as *type*, keeping its null, default, unique, index and version number, and a primary key a
    # primary key. Its size starts over, as `change_column` takes no `size:`, and its select alias (`as:`) is dropped.
    # A column the schema does not declare is nullable: nothing says otherwise.
    private def redeclared(name : Symbol, type : T.class, size : Int32? = nil) : Column(T) forall T
      declared = @table.columns[name]?
      return Column(T).new(name, null: true, size: size) unless declared
      if declared.is_a?(PrimaryKey)
        return PrimaryKey(T).new(name, auto_increment: declared.auto_increment?, default: declared.default)
      end
      Column(T).new(name, null: declared.null?, default: declared.default, unique: declared.unique?, size: size,
        index: declared.index?, version_number: declared.version_number?).tap do |column|
        column.comment = declared.comment
        column.collation = declared.collation if T == String
        column.precision = declared.precision if T == Time && !declared.is_a?(DecimalColumn)
        column.array = declared.array?
        column.zone = declared.zone? if T == Time
        declared.generated.try { |expression| column.generate(expression, declared.stored?) }
      end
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
      renamed = as_declared
      renamed.table_name = new_name
      rename = Expression::RenameTable.new(as_declared, new_name.to_s, renamed)
      @statements << rename
      @declaration.apply(rename)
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
      deferrable : Symbol? = nil,
      validate : Bool = true,
    )
      key = foreign_key_on(local_columns, references_table, references_columns, name, on_delete, on_update, deferrable)
      alter Expression::AddForeignKey.new(key, validate)
    end

    private def foreign_key_on(local_columns, references_table, references_columns, name, on_delete, on_update, deferrable = nil) : ForeignKey
      local = [local_columns].flatten
      referenced = table.referenced_columns(references_table, references_columns)
      unless local.size == referenced.size
        raise ArgumentError.new("Number of local columns must match number of referenced columns")
      end

      ForeignKey.new(
        table: as_declared,
        columns: local,
        references_table: references_table,
        references_columns: referenced,
        name: name.try(&.to_s),
        on_delete: on_delete,
        on_update: on_update,
        deferrable: deferrable
      )
    end

    # :ditto:
    def foreign_key(
      columns local_columns : Array(Symbol),
      references references_table : Symbol,
      references_columns : (Array(Symbol) | Symbol)? = nil,
      name : (String | Symbol)? = nil,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
      deferrable : Symbol? = nil,
      validate : Bool = true,
    )
      add_foreign_key(local_columns, references_table, references_columns, name, on_delete, on_update, deferrable, validate)
    end

    # :ditto:
    def foreign_key(
      column local_column : Symbol,
      references references_table : Symbol,
      references_columns : (Array(Symbol) | Symbol)? = nil,
      name : (String | Symbol)? = nil,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
      deferrable : Symbol? = nil,
      validate : Bool = true,
    )
      add_foreign_key(local_column, references_table, references_columns, name, on_delete, on_update, deferrable, validate)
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

    # Removes a foreign key and says what it was, with the arguments `add_foreign_key` takes, so the change
    # can be reversed. Without a name it drops the one `add_foreign_key` derives (`fk_<table>_<columns>`).
    #
    # **Example**  Removing a foreign key reversibly
    # ```
    # schema.alter :posts do
    #   remove_foreign_key columns: :user_id, references: :users, on_delete: :cascade
    # end
    # ```
    def remove_foreign_key(
      name : (Symbol | String)? = nil,
      *,
      columns local_columns : Symbol | Array(Symbol),
      references references_table : Symbol,
      references_columns : (Array(Symbol) | Symbol)? = nil,
      on_delete : Symbol = :no_action,
      on_update : Symbol = :no_action,
      deferrable : Symbol? = nil,
    )
      key = foreign_key_on(local_columns, references_table, references_columns, name, on_delete, on_update, deferrable)
      alter Expression::DropForeignKey.new(key.constraint_name, @table.table_name.to_s, Expression::AddForeignKey.new(key))
    end

    # Checks the rows of a foreign key added with `validate: false` (`VALIDATE CONSTRAINT`), by its name
    # or, with `columns:`, by the name `add_foreign_key` derives. PostgreSQL and CockroachDB; the other
    # databases raise. A rollback leaves the key validated: there is nothing to undo.
    #
    # **Example**
    # ```
    # schema.alter :posts do
    #   add_foreign_key :user_id, references: :users, validate: false
    # end
    # schema.alter :posts do
    #   validate_foreign_key columns: :user_id
    # end
    # ```
    def validate_foreign_key(name : Symbol | String)
      alter Expression::ValidateConstraint.new(name.to_s)
    end

    # :ditto:
    def validate_foreign_key(*, columns : Symbol | Array(Symbol))
      validate_foreign_key("fk_#{@table.table_name}_#{[columns].flatten.join("_")}")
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
    #
    # `where:` makes the index partial, and a `String` among the columns is an expression (the index then
    # needs a `name:`): both are SQL you write and go into the statement as they are. MySQL has no partial
    # indexes and raises `CQL::MySqlUnsupportedFeatureError`.
    #
    # `concurrently: true` builds the index without blocking writes on PostgreSQL (`CREATE INDEX
    # CONCURRENTLY`). PostgreSQL refuses that inside a transaction, so the block then runs without one, and
    # inside an open transaction it raises: a migration needs `disable_ddl_transaction!`. The other
    # databases build the index as they always do.
    #
    # ```
    # schema.alter :users do
    #   add_index :email, unique: true, where: "deleted_at IS NULL"
    #   add_index "lower(email)", name: "idx_users_lower_email", concurrently: true
    # end
    # ```
    def add_index(columns : Symbol | String | Array, unique : Bool = false, name : (String | Symbol)? = nil,
                  where : String? = nil, concurrently : Bool = false)
      index = Index.new(as_declared, [columns].flatten, unique, name.try(&.to_s), where)
      @statements << Expression::CreateIndex.new(index, concurrently: concurrently)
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
    #
    # `unique:` and `name:` say what the index was, as `add_index` takes them: the inverse creates it again.
    # So do `where:` and `concurrently:`; with `concurrently: true` PostgreSQL also drops it without
    # blocking writes (`DROP INDEX CONCURRENTLY`), under the rules `add_index` gives.
    def remove_index(columns : Symbol | String | Array, unique : Bool = false, name : (String | Symbol)? = nil,
                     where : String? = nil, concurrently : Bool = false)
      index = Index.new(as_declared, [columns].flatten, unique, name.try(&.to_s), where)
      undo = Expression::CreateIndex.new(index, concurrently: concurrently)
      @statements << Expression::DropIndex.new(index, undo, concurrently: concurrently)
    end

    # Drops an index by name. Its columns are not known, so the change has no inverse: write
    # `remove_index :email, name: ...` for one that has.
    #
    # **Example**  Dropping a named index
    # ```
    # schema.alter :users do
    #   remove_index name: "idx_users_full_name"
    # end
    # ```
    def remove_index(*, name : String | Symbol, concurrently : Bool = false)
      @statements << Expression::DropIndex.new(Index.new(as_declared, [] of Symbol, false, name.to_s), concurrently: concurrently)
    end

    # :nodoc:
    # Whether the block holds a change that must run outside a transaction on *dialect*.
    def outside_transaction?(dialect) : Bool
      dialect.concurrent_index? && @statements.any? do |change|
        change.is_a?(Expression::CreateIndex | Expression::DropIndex) && change.concurrently?
      end
    end

    @[Deprecated("Use `remove_index(name: ...)` instead")]
    def drop_index(name : Symbol)
      remove_index(name: name)
    end

    # Adds a CHECK constraint. *condition* is SQL you write and goes into the statement as it is, so never
    # build it from input. Without `name:` the constraint is named `chk_<table>_<8 hex digits>`, derived from
    # the condition, which is the name `remove_check` with the same condition drops.
    # Not on SQLite or MySQL, which raise `CQL::SQLiteUnsupportedFeatureError` / `CQL::MySqlUnsupportedFeatureError`.
    #
    # **Example**
    # ```
    # schema.alter :products do
    #   add_check "price > 0"
    #   add_check "stock >= 0", name: :stock_not_negative
    # end
    # ```
    def add_check(condition : String, name : (String | Symbol)? = nil, validate : Bool = true)
      constraint = CheckConstraint.new(condition, name.try(&.to_s) || check_name(condition))
      change Expression::AddCheck.new(constraint, validate)
    end

    # Checks the rows of a CHECK constraint added with `validate: false` (`VALIDATE CONSTRAINT`): the one
    # `add_check` named for the same condition, or the one called `name:`. PostgreSQL and CockroachDB.
    # A rollback leaves the check validated: there is nothing to undo.
    #
    # **Example**
    # ```
    # schema.alter :products do
    #   add_check "price > 0", validate: false
    # end
    # schema.alter :products do
    #   validate_check "price > 0"
    # end
    # ```
    def validate_check(condition : String)
      alter Expression::ValidateConstraint.new(check_name(condition))
    end

    # :ditto:
    def validate_check(*, name : String | Symbol)
      alter Expression::ValidateConstraint.new(name.to_s)
    end

    # Adds an exclusion constraint (PostgreSQL; the other databases raise): no two rows may match on
    # every listed element. *definition* is what follows `EXCLUDE`, written as SQL, and goes into the
    # statement as it is. Named `excl_<table>_<8 hex digits of the definition>` unless `name:` is given.
    #
    # **Example**
    # ```
    # schema.alter :bookings do
    #   add_exclusion "USING gist (room_id WITH =, during WITH &&)", name: :no_double_booking
    # end
    # ```
    def add_exclusion(definition : String, name : (String | Symbol)? = nil)
      alter Expression::AddExclusion.new(exclusion(definition, name))
    end

    # Drops the exclusion constraint `add_exclusion` named for the same definition, or the one called
    # `name:`. The definition is what the inverse adds back.
    def remove_exclusion(definition : String, name : (String | Symbol)? = nil)
      constraint = exclusion(definition, name)
      drop_constraint(constraint.name, ConstraintKind::Exclusion, Expression::AddExclusion.new(constraint))
    end

    # Drops an exclusion constraint by name. Its definition is not known, so the change has no inverse.
    def remove_exclusion(*, name : String | Symbol)
      drop_constraint(name.to_s, ConstraintKind::Exclusion, nil)
    end

    private def exclusion(definition : String, name : (String | Symbol)?) : ExclusionConstraint
      derived = "excl_#{@table.table_name}_#{Digest::SHA256.hexdigest(definition)[0, 8]}"
      ExclusionConstraint.new(definition, name.try(&.to_s) || derived)
    end

    # Drops the CHECK constraint `add_check` named for the same condition, or the one called `name:`.
    # The condition is what the inverse adds back. A check declared without a name in a table block was
    # named by the database: give that name.
    def remove_check(condition : String, name : (String | Symbol)? = nil)
      if name.nil? && @table.check_constraints.any? { |check| check.name.nil? && check.condition == condition }
        raise CQL::Error.new("#{@table.table_name} declares CHECK (#{condition}) without a name, so the database named it: use remove_check name: ...")
      end
      constraint = CheckConstraint.new(condition, name.try(&.to_s) || check_name(condition))
      drop_constraint(constraint.name.to_s, ConstraintKind::Check, Expression::AddCheck.new(constraint))
    end

    # Drops a CHECK constraint by name. Its condition is not known, so the change has no inverse.
    def remove_check(*, name : String | Symbol)
      drop_constraint(name.to_s, ConstraintKind::Check, nil)
    end

    private def drop_constraint(name : String, kind : ConstraintKind, undo : (Expression::AddCheck | Expression::AddUnique | Expression::AddExclusion)?) : Nil
      change Expression::DropConstraint.new(name, kind, undo)
    end

    # Adds a UNIQUE constraint, named `uq_<table>_<columns>` unless `name:` is given.
    # Not on SQLite, which raises `CQL::SQLiteUnsupportedFeatureError`: use `add_index ..., unique: true` there.
    #
    # **Example**
    # ```
    # schema.alter :members do
    #   add_unique [:team_id, :email]
    # end
    # ```
    def add_unique(columns : Symbol | Array(Symbol), name : (String | Symbol)? = nil)
      listed = [columns].flatten
      constraint = UniqueConstraint.new(listed, name.try(&.to_s) || unique_name(listed))
      change Expression::AddUnique.new(constraint)
    end

    # Drops the UNIQUE constraint `add_unique` named for the same columns (`uq_<table>_<columns>`), or the
    # one called `name:`. The columns are what the inverse adds back. A unique constraint declared without a
    # name in a table block was named by the database: give that name.
    def remove_unique(columns : Symbol | Array(Symbol), name : (String | Symbol)? = nil)
      listed = [columns].flatten
      if name.nil? && @table.unique_constraints.any? { |unique| unique.name.nil? && unique.columns == listed }
        raise CQL::Error.new("#{@table.table_name} declares UNIQUE (#{listed.join(", ")}) without a name, so the database named it: use remove_unique name: ...")
      end
      constraint = UniqueConstraint.new(listed, name.try(&.to_s) || unique_name(listed))
      drop_constraint(constraint.name.to_s, ConstraintKind::Unique, Expression::AddUnique.new(constraint))
    end

    # Drops a UNIQUE constraint by name. Its columns are not known, so the change has no inverse.
    def remove_unique(*, name : String | Symbol)
      drop_constraint(name.to_s, ConstraintKind::Unique, nil)
    end

    # Sets a column's default, or drops it with `to: nil`. Existing rows keep their values.
    # Not on SQLite, which raises `CQL::SQLiteUnsupportedFeatureError`.
    #
    # **Example**
    # ```
    # schema.alter :posts do
    #   change_default :status, to: "draft"
    #   change_default :views, to: nil
    # end
    # ```
    def change_default(column : Symbol, to default : DB::Any)
      changed = declared(column, "change_default").with_default(literal!(default, "change_default"))
      change Expression::ChangeDefault.new(changed)
    end

    # Sets a column's default and says which one it had (`from:`, nil for none), so the change can be reversed.
    #
    # **Example**
    # ```
    # schema.alter :posts do
    #   change_default :status, from: nil, to: "draft"
    # end
    # ```
    def change_default(column : Symbol, *, from previous : DB::Any, to default : DB::Any)
      changed = declared(column, "change_default").with_default(literal!(default, "change_default"))
      change Expression::ChangeDefault.new(changed, literal!(previous, "change_default"), reversible: true)
    end

    # Sets a column's comment; nil removes it. SQLite keeps no comments: there only the declaration changes.
    # MySQL restates the column to change its comment, so the column must be declared as the database has it.
    #
    # **Example**
    # ```
    # schema.alter :posts do
    #   change_comment :status, "draft, live or archived"
    # end
    # ```
    def change_comment(column : Symbol, comment : String?)
      queue_statement Expression::ChangeComment.new(as_declared, declared(column, "change_comment").with_comment(comment))
    end

    # Sets a column's comment and says which one it had (`from:`, nil for none), so the change can be reversed.
    #
    # **Example**
    # ```
    # schema.alter :posts do
    #   change_comment :status, "draft, live or archived", from: nil
    # end
    # ```
    def change_comment(column : Symbol, comment : String?, *, from previous : String?)
      changed = declared(column, "change_comment").with_comment(comment)
      queue_statement Expression::ChangeComment.new(as_declared, changed, previous, reversible: true)
    end

    # Sets the table's comment; nil removes it. SQLite keeps no comments: there only the declaration changes.
    #
    # **Example**
    # ```
    # schema.alter :posts do
    #   change_table_comment "One row per published post"
    # end
    # ```
    def change_table_comment(comment : String?)
      queue_statement Expression::ChangeTableComment.new(as_declared, comment)
    end

    # Sets the table's comment and says which one it had (`from:`, nil for none), so the change can be reversed.
    def change_table_comment(comment : String?, *, from previous : String?)
      queue_statement Expression::ChangeTableComment.new(as_declared, comment, previous, reversible: true)
    end

    # Allows (`true`) or refuses (`false`) NULL in a column. With `default:`, rows holding NULL are given
    # that value first, so the column can refuse NULL; the value is written into the statement as an escaped
    # literal. Not on SQLite, which raises `CQL::SQLiteUnsupportedFeatureError`.
    #
    # **Example**
    # ```
    # schema.alter :posts do
    #   change_null :subtitle, true
    #   change_null :status, false, default: "draft"
    # end
    # ```
    #
    # Its inverse is the opposite call, whatever the column was: `change_null :c, false` on a column that
    # already refused NULL is undone by allowing NULL.
    def change_null(column : Symbol, null : Bool, default : DB::Any = nil)
      raise ArgumentError.new("change_null #{column}, true takes no default: allowing NULL fills no row") if null && !default.nil?
      changed = declared(column, "change_null").with_null(null)
      @statements << Expression::FillNulls.new(as_declared, changed, literal!(default, "change_null")) unless default.nil?
      change Expression::ChangeNull.new(changed)
    end

    # Renames an index. Not on SQLite, which raises `CQL::SQLiteUnsupportedFeatureError`: drop the index and
    # add it under the new name there.
    #
    # **Example**
    # ```
    # schema.alter :users do
    #   rename_index :idx_users_mail, :idx_users_email
    # end
    # ```
    def rename_index(old_name : String | Symbol, new_name : String | Symbol)
      rename = Expression::RenameIndex.new(as_declared, old_name.to_s, new_name.to_s)
      @statements << rename
      @declaration.apply(rename)
    end

    # A default or fill value is written into DDL as a literal; these have no portable literal.
    private def literal!(value : DB::Any, verb : String) : DB::Any
      case value
      when Bytes            then raise ArgumentError.new("#{verb} cannot write a Bytes value as a literal: set it with schema.exec")
      when Float32, Float64 then raise ArgumentError.new("#{verb} cannot write #{value} as a literal") unless value.finite?
      end
      value
    end

    private def check_name(condition : String) : String
      "chk_#{@table.table_name}_#{Digest::SHA256.hexdigest(condition)[0, 8]}"
    end

    private def unique_name(columns : Array(Symbol)) : String
      "uq_#{@table.table_name}_#{columns.join("_")}"
    end

    private def declared(column : Symbol, verb : String) : BaseColumn
      @table.columns[column]? || raise CQL::Error.new("#{@table.table_name} has no column #{column} for #{verb}: declare it in the schema first#{rollback_hint}")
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
      @statements.map(&.accept(visitor)).reject(&.empty?)
    end

    # The SQL that undoes the block: the inverse of each change, last change first. A change that was not
    # given what its inverse needs raises `CQL::IrreversibleMigration`, which names the missing argument.
    # Rows filled by `change_null ..., default:` keep their value. A migration's `change` runs them when
    # it is rolled back; `Schema#alter` never does,
    # and the table's declaration is not changed by asking for them.
    #
    # **Example**
    # ```
    # alter_table = CQL::AlterTable.new(schema.users, schema)
    # alter_table.add_column :phone, String
    # alter_table.inverse_statements(schema.new_generator) # => ["ALTER TABLE users DROP COLUMN phone"]
    # ```
    def inverse_statements(visitor : Expression::Visitor) : Array(String)
      @statements.reverse.compact_map(&.inverse).map(&.accept(visitor)).reject(&.empty?)
    end

    # :nodoc:
    # Makes the declaration follow the block's inverses, last change first: what it must hold once
    # `inverse_statements` have run. Raises `CQL::IrreversibleMigration` like `inverse_statements`.
    # *target* is another declaration of the table to undo them on, when the block was built on a copy.
    def undo_declaration(target : CQL::Table = @table) : Nil
      declaration = Declaration.new(target)
      @statements.reverse.compact_map(&.inverse).each { |undo| declaration.apply(undo) }
    end

    # The statements as one script, each ended by `;` and a newline.
    def to_sql(visitor : Expression::Visitor) : String
      statements(visitor).join { |statement| "#{statement};\n" }
    end

    # Queues *action* and makes the table's declaration follow it.
    private def change(action : Expression::AlterAction) : Nil
      alter action
      @declaration.apply(action)
    end

    # Queues a statement of its own (not an `ALTER TABLE` clause) and makes the declaration follow it.
    private def queue_statement(statement : Expression::AlterAction) : Nil
      @statements << statement
      @declaration.apply(statement)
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
