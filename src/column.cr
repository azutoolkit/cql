require "./base_column"
require "db"
require "./table"

module CQL
  # A typed column in a table: its name, type, default value and constraints,
  # and the expression used to reference it in queries.
  #
  # **Example** Declaring columns
  #
  # ```
  # schema.table :members do
  #   primary :id, Int64
  #   column :name, String, null: false, default: "John"
  #   column :age, Int32, null: true
  # end
  # ```
  class Column(Type) < BaseColumn
    property sql_type : SQLType? = nil
    @as_name : String? = nil
    # :nodoc:
    property name : Symbol

    # :nodoc:
    getter? null : Bool = false
    # :nodoc:
    getter default : DB::Any = nil
    # :nodoc:
    getter? unique : Bool = false
    # :nodoc:
    property table : Table? = nil
    # :nodoc:
    property length : Int32? = nil
    # The declared length of a String column (`VARCHAR(size)`); SQLite and other types ignore it.
    getter size : Int32? = nil
    # :nodoc:
    property? index : Index? = nil
    # :nodoc:
    property? version_number : Bool = false

    # Create a new column instance; the type is the class's type argument (`Column(String)`).
    # Tables add columns with `Table#column` instead.
    # - **@param** : name (Symbol) - The name of the column
    # - **@param** : as_name (String, nil) - An optional alias for the column
    # - **@param** : null (Bool) - Whether the column allows null values (default: false)
    # - **@param** : default (DB::Any) - The default value for the column (default: nil)
    # - **@param** : unique (Bool) - Whether the column should have a unique constraint (default: false)
    # - **@param** : size (Int32, nil) - The size of the column (default: nil)
    # - **@param** : index (Index, nil) - The index for the column (default: nil)
    # - **@param** : version_number (Bool) - Whether this column is used for optimistic locking (default: false)
    #
    # **Example**
    #
    # ```
    # column = CQL::Column(String).new(:name)
    # ```
    def initialize(
      @name : Symbol,
      @as_name : String? = nil,
      @null : Bool = false,
      @default : DB::Any = nil,
      @unique : Bool = false,
      @size : Int32? = nil,
      @index : Index? = nil,
      @version_number : Bool = false,
      @sql_type : SQLType? = nil,
    )
    end

    # :nodoc:
    # A copy with another comment; the original is left as declared.
    def with_comment(comment : String?) : self
      copy = dup
      copy.comment = comment
      copy
    end

    # :nodoc:
    # A copy that allows or refuses NULL; the original is left as declared.
    def with_null(null : Bool) : self
      copy = dup
      copy.null = null
      copy
    end

    # :nodoc:
    # A copy with another default; the original is left as declared.
    def with_default(default : DB::Any) : self
      copy = dup
      copy.default = default
      copy
    end

    # :nodoc:
    def collation=(name : (String | Symbol)?) : Nil
      @collation = name.try { |given| collation_name!(given.to_s) }
    end

    # :nodoc:
    def comment=(@comment : String?) : Nil
    end

    # :nodoc:
    def precision=(digits : Int32?) : Nil
      @precision = digits.try { |given| timestamp_precision!(given) }
    end

    # :nodoc:
    def zone=(zone : Bool) : Nil
      raise ArgumentError.new("zone: applies to timestamp columns, and #{@name} is #{date? ? "a date" : Type}") if zone && !timestamp?
      @zone = zone
    end

    private def collation_name!(name : String) : String
      raise ArgumentError.new("collation: applies to String columns, and #{@name} is #{Type}") unless Type == String
      return name if name.matches?(COLLATION_NAME)
      raise ArgumentError.new("Invalid collation name #{name.inspect} for column #{@name}")
    end

    private def timestamp_precision!(digits : Int32) : Int32
      raise ArgumentError.new("precision: applies to timestamp columns, and #{@name} is #{date? ? "a date" : Type}") unless timestamp?
      return digits if TIMESTAMP_PRECISION.includes?(digits)
      raise ArgumentError.new("precision: must be between 0 and 6 for the timestamp #{@name}, got #{digits}")
    end

    # `CQL::Date` is `Time`: a date column says no.
    protected def timestamp? : Bool
      Type == Time && !date?
    end

    # :nodoc:
    # Whether the column is declared `DATE`: `Table#date`, or a Time column with `sql_type: :date`.
    def date? : Bool
      @sql_type.try(&.date?) || false
    end

    protected setter null : Bool
    protected setter default : DB::Any

    # Expressions for this column
    # - **@return** [Expression::BaseColumn] the column expression builder
    #
    # **Example**
    #
    # ```
    # column = schema.users.name
    # column.expression.eq("John")
    # ```
    def expression : Expression::BaseColumn
      Expression::TypedColumn(Type).new(self, @as_name)
    end

    def copy_declaration_to(table : Table) : BaseColumn
      copy = dup
      copy.reset_declaration_owner(table)
      copy
    end

    protected def reset_declaration_owner(@table : Table) : Nil
      @index = nil
      value = @default
      @default = value.dup if value.is_a?(Bytes)
    end

    def copy_to(table : Table) : BaseColumn
      Column(Type).new(@name, nil, @null, sql_type: @sql_type).tap(&.table=(table))
    end

    # Builds the expression qualified by a *table* alias (e.g. `c.name` for
    # `FROM customers AS c`). The column's own `as:` name is a select-list
    # alias, never a table qualifier, so it is not used here.
    def expression(table_alias : String?) : Expression::BaseColumn
      Expression::TypedColumn(Type).new(self, table_alias)
    end

    def strict_type
      Type
    end

    # The type a model property holding this column is written with, by name.
    def model_type : String
      strict_type.to_s
    end

    # The column's SQL type as the table's dialect writes it.
    def type
      element = element_type
      array? ? @table.not_nil!.schema.adapter.dialect.array_type(element) : element
    end

    # The type of the column, or of one element when it is an array.
    protected def element_type : String
      adapter = @table.not_nil!.schema.adapter
      if explicit = @sql_type
        case explicit
        in .text?
          raise ArgumentError.new("sql_type: :text requires String without size") unless Type == String && @size.nil?
          return "TEXT"
        in .timestamptz?
          raise ArgumentError.new("sql_type: :timestamptz requires Time") unless Type == Time
          raise CQL::Error.new("TIMESTAMPTZ requires PostgreSQL or CockroachDB") unless adapter.postgres_compatible?
          return adapter.dialect.timestamp_type("TIMESTAMPTZ", @precision)
        in .date?
          raise ArgumentError.new("sql_type: :date requires Time") unless Type == Time
          return "DATE"
        end
      end
      return adapter.dialect.zoned_timestamp_type(adapter.sql_type(Type), @precision) if zone?
      return adapter.dialect.timestamp_type(adapter.sql_type(Type), @precision) if timestamp?
      adapter.dialect.sized_type(adapter.sql_type(Type), @size)
    end
  end

  # A date-only column (`Table#date`). `CQL::Date` is `Time`, so the type alone cannot tell it from
  # a timestamp; this column declares itself `DATE` on every adapter. `AlterTable#add_column` and
  # `change_column` take a Crystal type, so `Date` there declares a timestamp unless `sql_type: :date` is given.
  class DateColumn(Type) < Column(Type)
    def copy_to(table : Table) : BaseColumn
      DateColumn(Type).new(@name, nil, @null, sql_type: @sql_type).tap(&.table=(table))
    end

    protected def element_type : String
      "DATE"
    end

    # :nodoc:
    def date? : Bool
      true
    end
  end

  # The type to name for a time of day where a Crystal type is asked for:
  # `add_column :opens_at, CQL::TimeOfDay`. In a table block it is `time`.
  module TimeOfDay
  end

  # A time of day without a date (`Table#time`): `TIME`. It is written and compared as text
  # (`"09:30:00"`), which every database reads as a time, and read back as the time since midnight
  # (`Time::Span`) except on SQLite, which gives the text. (Generic like `DateColumn`, and always
  # `TimeOfDayColumn(String)`.)
  class TimeOfDayColumn(Type) < Column(Type)
    def copy_to(table : Table) : BaseColumn
      TimeOfDayColumn(Type).new(@name, nil, @null).tap(&.table=(table))
    end

    # :nodoc:
    def precision=(digits : Int32?) : Nil
      if digits && !TIMESTAMP_PRECISION.includes?(digits)
        raise ArgumentError.new("precision: must be between 0 and 6 for the time #{@name}, got #{digits}")
      end
      @precision = digits
    end

    # :nodoc:
    def collation=(name : (String | Symbol)?) : Nil
      raise ArgumentError.new("collation: applies to String columns, and #{@name} is a time of day") if name
    end

    # A model holds a time of day as the database's driver reads it, not as the text it is written as.
    def model_type : String
      @table.not_nil!.schema.adapter.dialect.time_of_day_value_type
    end

    protected def element_type : String
      @table.not_nil!.schema.adapter.dialect.time_of_day_type(@precision)
    end
  end

  # A column that holds one of a fixed list of strings (`Table#enum_column`): `ENUM(...)` on MySQL, a
  # string column elsewhere, where the table adds a check constraint holding it to the list.
  #
  # With `type:` it is a column of an enum type the database holds (PostgreSQL's `CREATE TYPE ... AS ENUM`,
  # `create_enum` in a migration): the type keeps the list, and the column names it.
  class EnumColumn(Type) < Column(Type)
    getter values : Array(String) = [] of String
    # The enum type the column is of, nil for a column that keeps its own list.
    getter enum_type : String? = nil

    # :nodoc:
    def enum_type=(name : String | Symbol) : Nil
      @enum_type = Identifier.validate_qualified!(name.to_s, "enum type name")
    end

    # :nodoc:
    def values=(values : Array(String)) : Nil
      raise ArgumentError.new("values: needs at least one value for the enum #{@name}") if values.empty?
      raise ArgumentError.new("values: holds #{values.find { |value| values.count(value) > 1 }.inspect} twice for the enum #{@name}") if values.uniq.size != values.size
      @values = values.dup
    end

    def copy_to(table : Table) : BaseColumn
      copy = EnumColumn(Type).new(@name, nil, @null)
      copy.values = @values unless @values.empty?
      @enum_type.try { |name| copy.enum_type = name }
      copy.tap(&.table=(table))
    end

    protected def element_type : String
      schema = @table.not_nil!.schema
      dialect = schema.adapter.dialect
      if name = @enum_type
        return dialect.enum_type_name(name.split('.').join('.') { |part| schema.quote_identifiers ? dialect.quote_identifier(part) : part })
      end
      dialect.enum_type(schema.adapter.sql_type(Type), @values)
    end
  end
end
