module CQL
  module DSL
    # A model column in the typed query DSL (`where { age >= 18 }`).
    #
    # Comparisons only accept values of the column's own type *T*; anything else
    # is a compile-time error that names both types. Nullable columns are typed
    # by their non-nil type, and `== nil` / `!= nil` mean IS NULL / IS NOT NULL.
    class Col(T)
      getter expression : Expression::BaseColumn

      def initialize(@expression : Expression::BaseColumn)
      end

      # The same column, read as `T?` by `pluck`: for a column of a `left_joins` association, which a row with no
      # match reads as NULL.
      def nullable : NullableCol(T)
        NullableCol(T).new(@expression)
      end

      {% for name, sql in {"==" => "=", "!=" => "!=", "<" => "<", "<=" => "<=", ">" => ">", ">=" => ">=",
                           "eq" => "=", "neq" => "!=", "lt" => "<", "lte" => "<=", "gt" => ">", "gte" => ">="} %}
        def {{ name.id }}(value : T) : Expression::ConditionBuilder
          compare({{ sql }}, value)
        end

        def {{ name.id }}(other : Col(T)) : Expression::ConditionBuilder
          Expression::ConditionBuilder.new(Expression::CompareCondition.new(@expression, {{ sql }}, other.expression))
        end

        # An integer literal against a numeric column of another width (`id == 7` on an Int64 column).
        def {{ name.id }}(value : Int) : Expression::ConditionBuilder
          \{% if T < Number %}
            compare({{ sql }}, widen(value))
          \{% else %}
            \{% raise "CQL: cannot compare a #{T} column with an integer using `{{ name.id }}`" %}
          \{% end %}
        end

        # A float literal against a floating point column.
        def {{ name.id }}(value : Float) : Expression::ConditionBuilder
          \{% if T < Float %}
            compare({{ sql }}, T.new(value))
          \{% else %}
            \{% raise "CQL: cannot compare a #{T} column with a float using `{{ name.id }}`" %}
          \{% end %}
        end

        def {{ name.id }}(other : U) : NoReturn forall U
          \{% raise "CQL: cannot compare a #{T} column with #{U} using `{{ name.id }}`; use a #{T} value or another #{T} column" %}
        end
      {% end %}

      def ==(other : Nil) : Expression::ConditionBuilder
        null
      end

      def !=(other : Nil) : Expression::ConditionBuilder
        not_null
      end

      def null : Expression::ConditionBuilder
        Expression::ConditionBuilder.new(Expression::IsNull.new(@expression))
      end

      def not_null : Expression::ConditionBuilder
        Expression::ConditionBuilder.new(Expression::IsNotNull.new(@expression))
      end

      def in(values : Array(T)) : Expression::ConditionBuilder
        in_list(values)
      end

      # Integer literals against a numeric column of another width (`id.in([1, 2])` on Int64).
      def in(values : Array(Int)) : Expression::ConditionBuilder
        {% if T < Number %}
          in_list(values.map { |value| widen(value) })
        {% else %}
          {% raise "CQL: cannot compare a #{T} column with integers using `in`" %}
        {% end %}
      end

      def not_in(values : Array(T)) : Expression::ConditionBuilder
        self.in(values).not
      end

      def not_in(values : Array(Int)) : Expression::ConditionBuilder
        self.in(values).not
      end

      def between(min : T, max : T) : Expression::ConditionBuilder
        Expression::ConditionBuilder.new(Expression::Between.new(@expression, bindable(min), bindable(max)))
      end

      private def in_list(values : Array(T)) : Expression::ConditionBuilder
        Expression::ConditionBuilder.new(Expression::InCondition.new(@expression, bindables(values)))
      end

      private def widen(value : Int) : T
        T.new(value)
      rescue OverflowError
        raise ArgumentError.new("#{value} does not fit a #{T} column (#{@expression.alias_name}.#{@expression.column.name})")
      end

      private def compare(operator : String, value : T) : Expression::ConditionBuilder
        Expression::ConditionBuilder.new(Expression::Compare.new(@expression, operator, bindable(value)))
      end

      # Values the database driver cannot bind directly (UUID, ULID, ...) travel as text, enums as they are stored.
      private def bindable(value : T) : DB::Any
        {% if DB::Any >= T %}
          value.as(DB::Any)
        {% elsif T < Int %}
          value.to_i64.as(DB::Any)
        {% elsif T.stringify == "BigDecimal" %}
          CQL::Decimal.text(value).as(DB::Any)
        {% elsif T < Enum %}
          CQL::EnumStorage.value(value, @expression.column)
        {% else %}
          value.to_s.as(DB::Any)
        {% end %}
      end

      private def bindables(values : Array(T)) : Array(DB::Any)
        values.map { |value| bindable(value) }
      end
    end

    # String columns add pattern matching.
    class TextCol < Col(String)
      # :inherit:
      def nullable : NullableTextCol
        NullableTextCol.new(@expression)
      end

      def like(pattern : String) : Expression::ConditionBuilder
        @expression.like(pattern)
      end

      def not_like(pattern : String) : Expression::ConditionBuilder
        @expression.not_like(pattern)
      end

      def ilike(pattern : String) : Expression::ConditionBuilder
        @expression.ilike(pattern)
      end

      # Equal to *value*, ignoring letter case.
      def eq_ignore_case(value : String) : Expression::ConditionBuilder
        @expression.eq_ignore_case(value)
      end

      def not_ilike(pattern : String) : Expression::ConditionBuilder
        @expression.not_ilike(pattern)
      end

      # LIKE '%text%' with *text* matched literally.
      def contains(text : String) : Expression::ConditionBuilder
        @expression.contains(text)
      end

      # LIKE 'text%' with *text* matched literally.
      def starts_with(text : String) : Expression::ConditionBuilder
        @expression.starts_with(text)
      end

      # LIKE '%text' with *text* matched literally.
      def ends_with(text : String) : Expression::ConditionBuilder
        @expression.ends_with(text)
      end
    end

    # JSON columns add document predicates.
    class JsonCol < Col(JSON::Any)
      # :inherit:
      def nullable : NullableJsonCol
        NullableJsonCol.new(@expression)
      end

      def json_eq(path : Expression::JsonPath::Segment | Array(Expression::JsonPath::Segment), value : String | Int | Float | Bool) : Expression::ConditionBuilder
        @expression.json_eq(path, value)
      end

      def json_contains(value) : Expression::ConditionBuilder
        @expression.json_contains(value)
      end
    end

    # Marks the column classes of nullable properties, so a typed `pluck` reads them as `T?`.
    module Nullable
    end

    # A nullable column (`property age : Int32?`): the same predicates, read as `T?` by `pluck`.
    class NullableCol(T) < Col(T)
      include Nullable
    end

    # :ditto:
    class NullableTextCol < TextCol
      include Nullable
    end

    # :ditto:
    class NullableJsonCol < JsonCol
      include Nullable
    end

    # Reads the current column of *rs* as *kind* (which may include `Nil`), as models read it: UUIDs from native
    # values or text, JSON from its text.
    def self.read(rs : DB::ResultSet, kind : U.class) : U forall U
      {% begin %}
        {% base = U.union? ? U.union_types.reject { |type| type == Nil }.first : U %}
        {% if base == UUID || base == JSON::Any %}
          {% if base == UUID %}
            result = rs.read(UUID | String | Nil).try { |value| UUID.new(value.to_s) }
          {% else %}
            # Text on SQLite and MySQL, a parser from crystal-pg, a parsed document from the native PostgreSQL engine
            result = case value = rs.read(JSON::Any | JSON::PullParser | String | Nil)
                     when String           then JSON.parse(value)
                     when JSON::PullParser then JSON::Any.new(value)
                     else                       value
                     end
          {% end %}
          {% if U.nilable? %}
            result
          {% else %}
            raise DB::Error.new(null_read_message(U)) if result.nil?
            result
          {% end %}
        {% elsif U.nilable? %}
          rs.read(U)
        {% else %}
          value = rs.read(U | Nil)
          raise DB::Error.new(null_read_message(U)) if value.nil?
          value
        {% end %}
      {% end %}
    end

    private def self.null_read_message(kind) : String
      "CQL pluck: a NULL was read for a non-nilable #{kind} column; if it comes from a left_joins association, " \
      "mark the column `.nullable`"
    end
  end
end

# crystal-db reads a model's `JSON::Any` property with `rs.read(JSON::Any)`, which only crystal-pg answers (for json
# and jsonb columns). The other engines read the column's text, or the native PostgreSQL engine's document, the way
# `CQL::DSL.read` does.
abstract class DB::ResultSet
  def read(type : JSON::Any.class) : JSON::Any
    CQL::DSL.read(self, JSON::Any)
  end

  def read(type : JSON::Any?.class) : JSON::Any?
    CQL::DSL.read(self, JSON::Any?)
  end
end
