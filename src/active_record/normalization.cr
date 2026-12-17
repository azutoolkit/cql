module CQL::ActiveRecord
  # `normalizes` rewrites an attribute's value so it is stored and searched in one spelling.
  #
  # ```
  # class User
  #   include CQL::ActiveRecord::Model(Int64)
  #   db_context AppDB, :users
  #
  #   property email : String = ""
  #   normalizes :email, with: ->(value : String) { value.strip.downcase }
  # end
  #
  # user = User.new
  # user.email = " Ada@Example.COM " # => "ada@example.com"
  # User.find_by(email: "ADA@example.com ")
  # ```
  #
  # The function runs when the property is assigned, on the values a record holds before it is validated or written
  # (so values the constructor set are normalized too), on the values of keyword writes (`create!`, `update!`,
  # `insert_all`, `upsert_all`, `update_all`) and on the values of keyword finders (`where`, `find_by`, `exists?`,
  # `where.not`, `rewhere`, `delete_by!`), each element of an array value included. It does not run on rows read from
  # the database, on `Hash` arguments or on typed `where { }` blocks. It should give the same result when run twice.
  module Normalization
    # :nodoc:
    # *normalizer* applied to *value*: nil is left alone unless *nil_too*.
    def self.apply(normalizer : Proc(A, R), value : A, nil_too : Bool) forall A, R
      return value if value.nil? && !nil_too
      normalizer.call(value)
    end

    # :nodoc:
    # Each element of an `IN` list; the list's element type may be narrower than the function's argument
    # (`Array(String)` for a `String?` function).
    def self.apply(normalizer : Proc(A, R), value : Array(B), nil_too : Bool) forall A, B, R
      value.map { |element| apply(normalizer, element, nil_too) }
    end

    # :nodoc:
    # A value the function does not take (nil without `apply_to_nil`, another type) is left as it is.
    def self.apply(normalizer, value, nil_too : Bool)
      value
    end

    macro included
      # The attributes this class itself normalizes; a class also applies its ancestors'.
      CQL_NORMALIZED = [] of Nil

      macro inherited
        CQL_NORMALIZED = [] of Nil
      end

      # The value *value* becomes when it is assigned to *attribute*: `User.normalize_value_for(:email, " A@B ")`.
      # An attribute without a normalizer gives *value* back.
      def self.normalize_value_for(attribute : Symbol | String, value)
        \{% begin %}
          \{% names = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:CQL_NORMALIZED) }.map(&.constant(:CQL_NORMALIZED)).reduce([] of Nil) { |all, own| all + own }.uniq %}
          case attribute.to_s
          \{% for name in names %}
          when \{{ name.id.stringify }}
            CQL::ActiveRecord::Normalization.apply(cql_normalizer_\{{ name.id }}, value, cql_normalizes_nil_\{{ name.id }}?)
          \{% end %}
          else
            value
          end
        \{% end %}
      end

      # :nodoc:
      # *fields* (a `NamedTuple` of keyword arguments) with each normalized attribute's value normalized; other
      # values, and a `Hash`, are returned as they are.
      def self.cql_normalized(fields : F) forall F
        \{% begin %}
          \{% names = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:CQL_NORMALIZED) }.map(&.constant(:CQL_NORMALIZED)).reduce([] of Nil) { |all, own| all + own }.map(&.id.stringify) %}
          \{% if F < NamedTuple && F.keys.any? { |key| names.includes?(key.stringify) } %}
            {
              \{% for key in F.keys %}
                \{% if names.includes?(key.stringify) %}
                  \{{ key.stringify }}: CQL::ActiveRecord::Normalization.apply(cql_normalizer_\{{ key.id }}, fields[\{{ key.symbolize }}], cql_normalizes_nil_\{{ key.id }}?),
                \{% else %}
                  \{{ key.stringify }}: fields[\{{ key.symbolize }}],
                \{% end %}
              \{% end %}
            }
          \{% else %}
            fields
          \{% end %}
        \{% end %}
      end

      # :nodoc:
      # Runs the normalizer of the attribute stored under *key* (its column key) on the value just written to its
      # instance variable by `attributes`, `update_column(s)` or `from_hash`, which do not go through the setters.
      private def cql_normalize_assigned(key : Symbol) : Nil
        \{% begin %}
          \{% names = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:CQL_NORMALIZED) }.map(&.constant(:CQL_NORMALIZED)).reduce([] of Nil) { |all, own| all + own }.uniq %}
          \{% unless names.empty? %}
          case key
          \{% for name in names %}
          \{% ivar = @type.instance_vars.find { |var| var.name == name.id } %}
          \{% field = ivar && ivar.annotation(DB::Field) %}
          when :\{{ field && field[:key] ? field[:key].id : name.id }}
            self.\{{ name.id }} = @\{{ name.id }}
          \{% end %}
          else
          end
          \{% end %}
        \{% end %}
      end

      # Assigns *attribute*'s current value to it again, through its normalizer: for a record read from rows stored
      # before the normalizer existed. Raises `ArgumentError` for an attribute without a normalizer.
      def normalize_attribute(attribute : Symbol | String) : Nil
        \{% begin %}
          \{% names = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:CQL_NORMALIZED) }.map(&.constant(:CQL_NORMALIZED)).reduce([] of Nil) { |all, own| all + own }.uniq %}
          case attribute.to_s
          \{% for name in names %}
          when \{{ name.id.stringify }}
            self.\{{ name.id }} = @\{{ name.id }}
          \{% end %}
          else
            raise ArgumentError.new("#{self.class} does not normalize #{attribute}")
          end
        \{% end %}
      end

      # :nodoc:
      # Normalizes every normalized attribute of a new record, before it is validated or inserted: its constructor
      # set the instance variables without the setters. A saved record is left alone (its values were normalized
      # when assigned, and a row stored before the normalizer existed is changed only by `normalize_attribute`).
      def cql_normalize_attributes! : Nil
        return unless new_record?
        \{% begin %}
        \{% names = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:CQL_NORMALIZED) }.map(&.constant(:CQL_NORMALIZED)).reduce([] of Nil) { |all, own| all + own }.uniq %}
        \{% for name in names %}
          self.\{{ name.id }} = @\{{ name.id }}
        \{% end %}
        \{% end %}
      end
    end

    # Normalizes *attributes* with *with*, a function of the property's type (`->(value : String) { value.strip }`).
    # nil is left alone unless *apply_to_nil* (then *with* takes a nilable value). Declare it after the properties.
    macro normalizes(*attributes, with normalizer, apply_to_nil = false)
      {% for attribute in attributes %}
        {% name = attribute.id %}
        {% own_setter = @type.methods.find { |method| method.name == "#{name}=" && method.args.size == 1 } %}
        {% inherited_setter = @type.ancestors.reject(&.module?).map { |type| type.methods.find { |method| method.name == "#{name}=" && method.args.size == 1 } }.find { |method| method } %}
        {% setter = own_setter || inherited_setter %}
        {% unless setter %}
          {% raise "CQL normalizes error in #{@type}: `#{name}` has no setter yet. Declare `property #{name} : ...` before `normalizes :#{name}`." %}
        {% end %}
        {% if CQL_NORMALIZED.includes?(name.symbolize) %}
          {% raise "CQL normalizes error in #{@type}: `#{name}` is normalized twice. Give `normalizes :#{name}` one function." %}
        {% end %}
        {% normalized_above = @type.ancestors.any? { |type| !type.module? && type.has_constant?(:CQL_NORMALIZED) && type.constant(:CQL_NORMALIZED).includes?(name.symbolize) } %}
        {% CQL_NORMALIZED << name.symbolize %}

        # :nodoc:
        def self.cql_normalizer_{{ name }}
          {{ normalizer }}
        end

        # :nodoc:
        def self.cql_normalizes_nil_{{ name }}? : Bool
          {{ apply_to_nil }}
        end

        # An ancestor's normalizing setter already asks `self.class` for the normalizer.
        {% unless normalized_above %}
        # Has the property setter's type restriction, so it replaces that setter rather than adding an overload.
        def {{ name }}=(value{% if setter.args.first.restriction %} : {{ setter.args.first.restriction }}{% end %})
          normalized = CQL::ActiveRecord::Normalization.apply(self.class.cql_normalizer_{{ name }}, value, self.class.cql_normalizes_nil_{{ name }}?)
          {% if own_setter %}
            previous_def(normalized)
          {% else %}
            super(normalized)
          {% end %}
        end
        {% end %}
      {% end %}
    end
  end
end
