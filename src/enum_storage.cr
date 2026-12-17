require "db"

module CQL
  # How a model's Crystal enum attribute is stored: as its underscored member name in a text column
  # (`TicketStatus::InReview` as `"in_review"`), as its number in any other column. Reading takes either.
  module EnumStorage
    # The value *member* is bound as in *column*: its name in a text column, else its number, as wide as an
    # integer column (as the enum's own type when the column is not known). A `@[Flags]` enum has no single name for
    # a combined value, so a text column refuses one.
    def self.value(member : E, column : BaseColumn?) : DB::Any forall E
      kind = column.try(&.strict_type)
      if kind == String
        {% if E.annotation(Flags) %}
          raise ArgumentError.new("#{E} is a @[Flags] enum: store it in an integer column, not the text column #{column.try(&.name)}")
        {% end %}
        return member.to_s.underscore.as(DB::Any)
      end
      number = member.value
      return number.to_i64.as(DB::Any) if kind == Int64
      return number.to_i32.as(DB::Any) if kind == Int32
      (number.is_a?(Int64) ? number : number.to_i32).as(DB::Any)
    end

    # The values of *fields* (a `NamedTuple` or `Hash`) keyed by column, as they are bound: enum members as they are
    # stored in their column of *table*, other values as they are.
    def self.bindings(fields, table : Table?) : Hash(Symbol, DB::Any)
      bound = {} of Symbol => DB::Any
      fields.each { |key, value| bound[key] = binding(value, table.try(&.columns[key]?)) }
      bound
    end

    private def self.binding(value : Enum, column : BaseColumn?) : DB::Any
      value(value, column)
    end

    # A document is bound as its JSON text.
    private def self.binding(value : JSON::Any, column : BaseColumn?) : DB::Any
      value.to_json
    end

    private def self.binding(value, column : BaseColumn?) : DB::Any
      value.as(DB::Any)
    end

    # The member of *type* that *value* (a member, a stored name or a stored number) names, or nil.
    def self.member?(type : E.class, value) : E? forall E
      case value
      when E      then value
      when String then E.parse?(value)
      when Int    then E.from_value?(value)
      end
    end

    # The member a stored *value* names; raises `DB::Error` for a name or number *type* does not have.
    def self.member!(type : E.class, value) : E forall E
      member?(type, value) || raise DB::Error.new("#{value.inspect} is not a #{E} (#{E.names.join(", ")})")
    end
  end
end

# crystal-db reads an enum from its name or number (`rs.read(Status)`), but not a nilable one: a model
# property `status : Status?`, or one with a default, is read as `Status | Nil`.
abstract class DB::ResultSet
  def read(type : Enum?.class)
    value = read
    value.nil? ? nil : cql_enum_member(type, value)
  end

  private def cql_enum_member(type : E?.class, value) : E forall E
    CQL::EnumStorage.member!(E, value)
  end
end
