require "../exceptions"

module CQL
  module ActiveRecord
    module Validations
      # :nodoc:
      # Normalizes the record's attributes before its rules run; a model's `Normalization` replaces this.
      def cql_normalize_attributes! : Nil
      end

      alias AllNumbers = Int32 | Int64 | UInt32 | UInt64 | Float32 | Float64?

      # One failed rule: the field, the message and, for the built-in predicates, the rule's name (`:presence`,
      # `:size`, ...), which `CQL::Errors#details` reports. Two errors are equal when field and message are.
      struct Error
        getter field : Symbol
        getter message : String
        getter type : Symbol?

        def initialize(@field : Symbol, @message : String, @type : Symbol? = nil)
        end

        def ==(other : Error) : Bool
          field == other.field && message == other.message
        end

        def hash(hasher)
          hasher = field.hash(hasher)
          message.hash(hasher)
        end
      end

      alias Errors = ::CQL::Errors

      module Equal
        def eq?(value, other)
          return false if value.nil? || other.nil?
          value == other
        end
      end

      module GreaterThan
        def gt?(value : AllNumbers, compare : AllNumbers)
          return false if value.nil? || compare.nil?
          value > compare
        end

        def gt?(value : Float, compare : Float)
          return false if value.nil? || compare.nil?
          value > compare
        end

        def gt?(value : Time, compare : Time)
          return false if value.nil? || compare.nil?
          value > compare
        end
      end

      module Exclusion
        def exclude?(value, exclusion : Array)
          return false if value.nil? || exclusion.nil?
          !exclusion.includes?(value)
        end

        def exclude?(value, exclusion : Range)
          return false if value.nil? || exclusion.nil?
          !exclusion.includes?(value)
        end
      end

      module GreaterThanOrEqual
        def gte?(value : AllNumbers, compare : AllNumbers)
          return false if value.nil? || compare.nil?
          value >= compare
        end

        def gte?(value : Time, compare : Time)
          return false if value.nil? || compare.nil?
          value >= compare
        end
      end

      module Inclusion
        def in?(value, included : Array)
          return false if value.nil? || included.nil?
          included.includes?(value)
        end

        def in?(value, included : Range)
          return false if value.nil? || included.nil?
          included.includes?(value)
        end
      end

      module LessThan
        def lt?(value : AllNumbers, compare : AllNumbers)
          return false if value.nil? || compare.nil?
          value < compare
        end

        def lt?(value : Time, compare : Time)
          return false if value.nil? || compare.nil?
          value < compare
        end
      end

      module LessThanOrEqual
        def lte?(value : AllNumbers, compare : AllNumbers)
          return false if value.nil? || compare.nil?
          value <= compare
        end

        def lte?(value : Time, compare : Time)
          return false if value.nil? || compare.nil?
          value <= compare
        end
      end

      module Presence
        def presence?(value, other)
          (!value.nil? && !value.empty?)
        end
      end

      module RegularExpression
        def match?(value : String, regex : Regex)
          !value.match(regex).nil?
        end
      end

      module Required
        def required?(value, other)
          !value.nil?
        end
      end

      module Confirmation
        def confirmation?(value, confirmation_value)
          return false if value.nil? || confirmation_value.nil?
          value == confirmation_value
        end
      end

      module Acceptance
        def accept?(value, accepted_values = true)
          return false if value.nil?
          # If accepted_values is true, use default acceptance values
          if accepted_values == true
            default_accepted = [true, "true", "1", "on", "yes"]
            default_accepted.includes?(value)
          else
            case accepted_values
            when Array
              accepted_values.includes?(value)
            else
              value == accepted_values
            end
          end
        end
      end

      module Size
        def size?(value, size : AllNumbers)
          return false if value.nil? || size.nil?
          value.size == size
        end

        def size?(value, size : Range)
          return false if value.nil? || size.nil?
          size.includes?(value.size)
        end
      end

      module Predicates
        include Equal
        include Exclusion
        include GreaterThan
        include GreaterThanOrEqual
        include Inclusion
        include LessThan
        include LessThanOrEqual
        include RegularExpression
        include Size
        include Presence
        include Required
        include Confirmation
        include Acceptance
      end

      class Constraint
        include Predicates

        @errors = Array(Error).new

        def initialize(&block : Constraint, Array(Error) -> Nil)
          @block = block
        end

        def valid? : Array(Error)
          @block.call(self, @errors)
          @errors
        end
      end

      abstract class CustomValidator
        include Predicates

        def initialize(@record)
        end

        abstract def valid? : Array(Error)
      end

      # Raised by `validate!`, and so by `save`, `save!` and the instance `create!`; `error_fields` and
      # `error_messages` list each failed rule.
      class ValidationError < CQL::RecordInvalid
        def initialize(errors : Array(Validations::Error) = [] of Validations::Error)
          super(errors.map(&.message).join(","), errors.map { |error| {field: error.field, message: error.message} })
        end

        def self.new(errors : ::CQL::Errors)
          new(errors.to_a)
        end
      end

      macro use(*validators)
        {% for validator in validators %}
        {% @type.constant(:SCHEMA_VALIDATORS) << validator %}
        {% end %}
      end

      # Options of `validate` and `validate_with` that are not predicates.
      RULE_OPTIONS = %w[message on if unless allow_nil allow_blank]

      macro validate(attribute, **options)
        {% valid_predicates = %w[eq exclude gt gte in lt lte match size presence required confirmation accept uniqueness] %}
        {% for predicate, expected_value in options %}
          {% unless ::CQL::ActiveRecord::Validations::RULE_OPTIONS.includes?(predicate.stringify) || valid_predicates.includes?(predicate.stringify) %}
            {{ raise "CQL validation error in #{@type}: unsupported predicate `#{predicate}` for `#{attribute}`. Supported predicates: #{valid_predicates.join(", ").id}; options: #{::CQL::ActiveRecord::Validations::RULE_OPTIONS.join(", ").id}." }}
          {% end %}
        {% end %}
        {% if options[:on] && !options[:on].is_a?(SymbolLiteral) %}
          {{ raise "CQL validation error in #{@type}: `on:` for `#{attribute}` must be a symbol such as :create or :update, got #{options[:on]}." }}
        {% end %}
        {% for key in [:if, :unless] %}
          {% if options[key] && !options[key].is_a?(SymbolLiteral) %}
            {{ raise "CQL validation error in #{@type}: `#{key.id}:` for `#{attribute}` must name a method, such as :published?, got #{options[key]}." }}
          {% end %}
        {% end %}
        {% for key in [:allow_nil, :allow_blank] %}
          {% if options.keys.any? { |given| given.stringify == key.id.stringify } && !options[key].is_a?(BoolLiteral) %}
            {{ raise "CQL validation error in #{@type}: `#{key.id}:` for `#{attribute}` must be true or false, got #{options[key]}." }}
          {% end %}
        {% end %}
        {% unique = options[:uniqueness] %}
        {% if options.keys.any? { |given| given.stringify == "uniqueness" } %}
          {% if unique.is_a?(NamedTupleLiteral) || unique.is_a?(HashLiteral) %}
            {% for key, value in unique %}
              {% if key.id.stringify == "scope" %}
                {% unless value.is_a?(SymbolLiteral) || (value.is_a?(ArrayLiteral) && value.all?(&.is_a?(SymbolLiteral))) %}
                  {{ raise "CQL validation error in #{@type}: `uniqueness:` `scope:` for `#{attribute}` must be a symbol or an array of symbols, got #{value}." }}
                {% end %}
              {% elsif key.id.stringify == "case_sensitive" %}
                {% unless value.is_a?(BoolLiteral) %}
                  {{ raise "CQL validation error in #{@type}: `uniqueness:` `case_sensitive:` for `#{attribute}` must be true or false, got #{value}." }}
                {% end %}
              {% else %}
                {{ raise "CQL validation error in #{@type}: `uniqueness:` for `#{attribute}` takes scope: and case_sensitive:, not `#{key.id}:`." }}
              {% end %}
            {% end %}
          {% elsif unique != true %}
            {{ raise "CQL validation error in #{@type}: `uniqueness:` for `#{attribute}` must be true or {scope: ..., case_sensitive: ...}, got #{unique}." }}
          {% end %}
        {% end %}
        {% @type.constant(:SCHEMA_VALIDATIONS) << {attribute, options} %}
      end

      # Registers a method that checks the record and calls `errors.add`. It runs after the `validate` rules, in
      # declaration order, with the same `on:`, `if:` and `unless:` options.
      #
      # ```
      # validate_with :ends_after_start, on: :create, if: :scheduled?
      # ```
      macro validate_with(method, **options)
        {% for key, value in options %}
          {% unless %w[on if unless].includes?(key.stringify) %}
            {{ raise "CQL validation error in #{@type}: `validate_with #{method}` takes on:, if: and unless:, not `#{key}:`." }}
          {% end %}
        {% end %}
        {% unless method.is_a?(SymbolLiteral) %}
          {{ raise "CQL validation error in #{@type}: `validate_with` takes a method name such as :check_dates, got #{method}." }}
        {% end %}
        {% if options[:on] && !options[:on].is_a?(SymbolLiteral) %}
          {{ raise "CQL validation error in #{@type}: `on:` for `#{method}` must be a symbol such as :create or :update, got #{options[:on]}." }}
        {% end %}
        {% for key in [:if, :unless] %}
          {% if options[key] && !options[key].is_a?(SymbolLiteral) %}
            {{ raise "CQL validation error in #{@type}: `#{key.id}:` for `#{method}` must name a method, such as :published?, got #{options[key]}." }}
          {% end %}
        {% end %}
        {% @type.constant(:METHOD_VALIDATIONS) << {method, options} %}
      end

      # :nodoc:
      # The columns a unique violation of the model's table *table_name* names, sorted: those the error carries
      # (SQLite), else those of the unique index or constraint of *table* it names (declared names, or PostgreSQL's
      # `<table>_<columns>_key`). Nil when unknown, when the error names another table (a callback's write), or for
      # an index on an expression.
      def self.violated_columns(error : CQL::RecordNotUnique, table : CQL::Table?, table_name : String) : Array(String)?
        if (named = error.table) && named.split('.').last != table_name
          return
        end
        if error.is_a?(CQL::ConstraintError) && !error.columns.empty?
          return error.columns.sort
        end
        name = error.constraint || return
        table || return
        if index = table.indexes.find { |declared| declared.unique? && declared.index_name == name }
          return if index.expression?
          return index.columns.map(&.to_s).sort!
        end
        if constraint = table.unique_constraints.find { |declared| declared.name == name || "#{table.table_name}_#{declared.columns.join("_")}_key" == name }
          return constraint.columns.map(&.to_s).sort!
        end
        table.columns.each do |column_name, column|
          return [column_name.to_s] if column.unique? && name == "#{table.table_name}_#{column_name}_key"
        end
        nil
      end

      # :nodoc:
      # Whether *value* is blank for `allow_blank:`: nil, an empty or whitespace String, or an empty collection.
      def self.blank?(value) : Bool
        case value
        when Nil    then true
        when String then value.blank?
        else
          value.responds_to?(:empty?) ? value.empty? : false
        end
      end

      # Whether a rule declared with `on: on` runs in *context*; a rule without `on:` runs in every context.
      def self.applies?(on : Symbol?, context : Symbol?) : Bool
        on.nil? || on == context
      end

      # Without persistence a record is neither created nor updated, so only rules without `on:` run.
      # A module method, so a model's own definition (see `Persistence`) wins whatever the include order.
      private def default_validation_context : Symbol?
        nil
      end

      macro predicates
        module Predicates
          {{yield}}
        end
      end

      # Builds the model's `Validator` from its own rules and its ancestors' (ancestors first), so a
      # subclass checks the parent's rules and its own, and the parent never checks a subclass's.
      macro create_validator
        {% type_validator = @type %}
        {% chain = ([type_validator] + type_validator.ancestors).select { |type| !type.module? && type.has_constant?(:SCHEMA_VALIDATIONS) } %}
        {% all_validations = [] of Nil %}
        {% all_validators = [] of Nil %}
        {% all_method_validations = [] of Nil %}
        {% for index in (1..chain.size) %}
          {% all_validations = all_validations + chain[chain.size - index].constant(:SCHEMA_VALIDATIONS) %}
          {% all_validators = all_validators + chain[chain.size - index].constant(:SCHEMA_VALIDATORS) %}
          {% all_method_validations = all_method_validations + chain[chain.size - index].constant(:METHOD_VALIDATIONS) %}
        {% end %}
        {% all_validators = all_validators.uniq %}
        {% all_method_validations = all_method_validations.uniq %}
        {% method_owners = ([type_validator] + type_validator.ancestors).reject { |type| type.type_vars.size > 0 } %}
        {% for rule in all_method_validations %}
          {% unless method_owners.any? { |type| type.methods.any? { |method| method.name == rule[0].id.stringify } } %}
            {{ raise "CQL validation error in #{type_validator}: `validate_with #{rule[0]}` names no method. Define `#{rule[0].id}`, which calls errors.add for what is wrong." }}
          {% end %}
        {% end %}
        {% for rule in all_validations + all_method_validations %}
          {% for key in [:if, :unless] %}
            {% condition = rule[1][key] %}
            {% if condition %}
              {% unless method_owners.any? { |type| type.methods.any? { |method| method.name == condition.id.stringify } } %}
                {{ raise "CQL validation error in #{type_validator}: `#{key.id}: :#{condition.id}` for `#{rule[0]}` names no method. Define `#{condition.id}`, returning true when the rule should #{key == :unless ? "be skipped".id : "run".id}." }}
              {% end %}
            {% end %}
          {% end %}
        {% end %}
        {% for validation in all_validations %}
          {% name = validation[0] %}
          {% options = validation[1] %}
          {% unless chain.any? { |type| type.methods.any? { |method| method.name == name.id.stringify } } %}
            {{ raise "CQL validation error in #{type_validator}: unknown attribute `#{name}`. Define a readable property or getter for `#{name}` before calling `validate :#{name}`." }}
          {% end %}
          {% for predicate, expected_value in options %}
            {% if predicate.stringify == "confirmation" %}
              {% unless chain.any? { |type| type.methods.any? { |method| method.name == expected_value.id.stringify } } %}
                {{ raise "CQL validation error in #{type_validator}: confirmation target `#{expected_value}` for `#{name}` does not exist. Define a readable property or getter for `#{expected_value}` before the validation." }}
              {% end %}
            {% end %}
          {% end %}
        {% end %}

        # Runs this class's `Validator`; defined here so the name resolves in the class itself, not
        # in the scope of the parent that defines `errors`.
        private def cql_validation_errors(context : Symbol?, conditions : Array(Bool))
          Validator.validate(self, context, conditions)
        end

        # Adds the error of the `uniqueness:` rule whose attribute and `scope:` are the columns *error* names, and
        # answers whether there was one: the database refused what the rule's query let through (two writers).
        private def cql_unique_violation_error?(error : ::CQL::RecordNotUnique) : Bool
          {% unique_rules = all_validations.select { |validation| validation[1][:uniqueness] } %}
          {% if unique_rules.empty? %}
            false
          {% else %}
            columns = ::CQL::ActiveRecord::Validations.violated_columns(error, persistence_schema.tables[self.class.table]?, self.class.table.to_s)
            return false unless columns
            {% for validation in unique_rules %}
              {% unique = validation[1][:uniqueness] %}
              {% scope = (unique.is_a?(NamedTupleLiteral) || unique.is_a?(HashLiteral)) ? unique[:scope] : nil %}
              {% scope = scope.is_a?(ArrayLiteral) ? scope : (scope ? [scope] : [] of Nil) %}
              if columns == {{ ([validation[0]] + scope).map(&.id.stringify).uniq.sort }}
                errors.add(:{{validation[0].id}}, {{validation[1][:message] || "#{validation[0].id} has already been taken"}}, :taken)
                return true
              end
            {% end %}
            false
          {% end %}
        end

        # Runs the `uniqueness:` rules that apply (*conditions*, in rule order): one query each, through the
        # record's own binding, for another row with the same value (and the same `scope:` values). A nil value
        # is not checked, nor a blank one under `allow_blank:`.
        private def cql_uniqueness_validations(conditions : Array(Bool)) : Nil
          {% for validation, rule_index in all_validations %}
            {% name = validation[0] %}
            {% options = validation[1] %}
            {% unique = options[:uniqueness] %}
            {% if unique %}
              {% settings = (unique.is_a?(NamedTupleLiteral) || unique.is_a?(HashLiteral)) ? unique : {scope: nil} %}
              {% scope = settings[:scope] %}
              {% scope = (scope.is_a?(ArrayLiteral) ? scope : (scope ? [scope] : [] of Nil)).reject { |column| column.id == name.id } %}
              {% for column in scope %}
                {% unless chain.any? { |type| type.methods.any? { |method| method.name == column.id.stringify } } %}
                  {{ raise "CQL validation error in #{type_validator}: `uniqueness:` `scope: :#{column.id}` for `#{name}` names no attribute. Define a readable property or getter for `#{column.id}`." }}
                {% end %}
              {% end %}
              {% value = "unique_#{rule_index}".id %}
              if conditions[{{rule_index}}] && !({{value}} = {{name.id}}).nil? {% if options[:allow_blank] == true %}&& !::CQL::ActiveRecord::Validations.blank?({{value}}){% end %}
                taken = CQL::ActiveRecord::DefaultScope.skip { persistence_model.query }
                {% if settings[:case_sensitive] == false %}
                  taken = taken.where { {{name.id}}.eq_ignore_case({{value}}.to_s) }
                {% else %}
                  taken = taken.where({{name.id}}: {{value}})
                {% end %}
                {% unless scope.empty? %}
                  taken = taken.where({{ scope.map { |column| "#{column.id}: #{column.id}" }.join(", ").id }})
                {% end %}
                found = taken.limit(2).ids(as: typeof(_cql_key!))
                if found.any? { |other| other != _cql_key }
                  errors.add(:{{name.id}}, {{options[:message] || "#{name.id} has already been taken"}}, :taken)
                end
              end
            {% end %}
          {% end %}
        end

        # Whether each `validate` rule runs in *context*, in rule order: its `on:`, then its `if:` / `unless:`,
        # which are called only for a rule of this context. Read here, in the model, so they may be private.
        private def cql_rule_conditions(context : Symbol?) : Array(Bool)
          conditions = [] of Bool
          {% for validation in all_validations %}
            {% options = validation[1] %}
            conditions << (::CQL::ActiveRecord::Validations.applies?({{options[:on]}}, context) {% if options[:if] %}&& !!{{options[:if].id}}{% end %} {% if options[:unless] %}&& !{{options[:unless].id}}{% end %})
          {% end %}
          conditions
        end

        # Runs the `validate_with` methods that apply in *context*.
        private def cql_method_validations(context : Symbol?) : Nil
          {% for rule in all_method_validations %}
            {% options = rule[1] %}
            if ::CQL::ActiveRecord::Validations.applies?({{options[:on]}}, context) {% if options[:if] %}&& {{options[:if].id}}{% end %} {% if options[:unless] %}&& !{{options[:unless].id}}{% end %}
              {{rule[0].id}}
            end
          {% end %}
        end

        class Validator
          def self.validate(instance : {{type_validator}}, context : Symbol?, conditions : Array(Bool))
            rules = Array(Constraint | CustomValidator).new
            validations(rules, instance, context, conditions)
            rules.reduce([] of Error) do |errors, rule|
              errors + rule.valid?
            end
          end

          private def self.validations(rules, instance, context : Symbol?, conditions : Array(Bool))
            {% for validator in all_validators %}
            rules << {{validator}}.new(instance)
            {% end %}

            rules << Constraint.new do |rule, errors|
              {% for validation, rule_index in all_validations %}
                {% name = validation[0] %}
                {% options = validation[1] %}
                # The getter is read only for a rule that runs; `!value.nil?` narrows it for the predicates under
                # allow_nil: / allow_blank:.
                {% value = "value_#{rule_index}".id %}
                if conditions[{{rule_index}}]
                  {{value}} = instance.{{name.id}}
                  if {% if options[:allow_blank] == true %}!{{value}}.nil? && !::CQL::ActiveRecord::Validations.blank?({{value}}){% elsif options[:allow_nil] == true %}!{{value}}.nil?{% else %}true{% end %}
                  {% for predicate, expected_value in options %}
                    {% if !::CQL::ActiveRecord::Validations::RULE_OPTIONS.includes?(predicate.stringify) && predicate.stringify != "uniqueness" %}
                      {% if predicate.stringify == "confirmation" %}
                      unless rule.confirmation?({{value}}, instance.{{expected_value.id}})
                        errors << Error.new(:{{name.id}}, {{options[:message] || "#{name.id} confirmation doesn't match"}}, :confirmation)
                      end
                      {% else %}
                      unless rule.{{predicate.id}}?({{value}}, {{expected_value}})
                        {% default_msg = "Invalid #{name.id}" %}
                        {% if predicate.stringify == "required" %}
                          {% default_msg = "#{name.id} is required" %}
                        {% elsif predicate.stringify == "eq" %}
                          {% default_msg = "#{name.id} must be equal to #{expected_value}" %}
                        {% elsif predicate.stringify == "gt" %}
                          {% default_msg = "#{name.id} must be greater than #{expected_value}" %}
                        {% elsif predicate.stringify == "gte" %}
                          {% default_msg = "#{name.id} must be greater than or equal to #{expected_value}" %}
                        {% elsif predicate.stringify == "lt" %}
                          {% default_msg = "#{name.id} must be less than #{expected_value}" %}
                        {% elsif predicate.stringify == "lte" %}
                          {% default_msg = "#{name.id} must be less than or equal to #{expected_value}" %}
                        {% elsif predicate.stringify == "in" %}
                          {% default_msg = "#{name.id} must be included in #{expected_value}" %}
                        {% elsif predicate.stringify == "exclude" %}
                          {% default_msg = "#{name.id} must not be included in #{expected_value}" %}
                        {% elsif predicate.stringify == "match" %}
                          {% default_msg = "#{name.id} must match the pattern #{expected_value}" %}
                        {% elsif predicate.stringify == "size" %}
                          {% default_msg = "#{name.id} must have a size of #{expected_value}" %}
                        {% elsif predicate.stringify == "presence" %}
                          {% default_msg = "#{name.id} must be present" %}
                        {% elsif predicate.stringify == "accept" %}
                          {% default_msg = "#{name.id} must be accepted" %}
                        {% end %}
                        errors << Error.new(:{{name.id}}, {{options[:message] || default_msg}}, {{predicate.symbolize}})
                      end
                      {% end %}
                    {% end %}
                  {% end %}
                  end
                end
              {% end %}
            end
          end
        end
      end

      macro included
        SCHEMA_VALIDATORS  = [] of Nil
        SCHEMA_VALIDATIONS = [] of Nil
        METHOD_VALIDATIONS = [] of Nil

        # A subclass declares its own rules and gets its own `Validator`, which also checks the parent's.
        macro inherited
          SCHEMA_VALIDATORS  = [] of Nil
          SCHEMA_VALIDATIONS = [] of Nil
          METHOD_VALIDATIONS = [] of Nil

          macro finished
            create_validator
          end
        end

        # What the last validation found. Each run replaces the object rather than clearing it, so a struct
        # record copied before a run keeps its own errors after it; until then a copy shares the object. A struct
        # model's `==` and `hash` include it. Never read from or written to the database, JSON or YAML.
        @[DB::Field(ignore: true)]
        @[JSON::Field(ignore: true)]
        @[YAML::Field(ignore: true)]
        @cql_errors : ::CQL::Errors? = nil

        # Runs the rules and answers whether none failed; `errors` then holds what they found.
        # Rules declared with `on:` run only in *context*; without one, `default_validation_context` picks it.
        def valid?(context : Symbol? = nil) : Bool
          run_validations(context, fresh: true).empty?
        end

        # The opposite of `valid?`.
        def invalid?(context : Symbol? = nil) : Bool
          !valid?(context)
        end

        # Runs the rules and raises `ValidationError` when one failed; `errors` then holds what they found.
        def validate!(context : Symbol? = nil) : Bool
          errors = run_validations(context, fresh: true)
          errors.empty? || raise ValidationError.new(errors)
        end

        # What the last `valid?`, `validate!` or `save` found, including errors added with `errors.add`. It is not
        # recomputed when an attribute changes: call `valid?` again. A record never validated is validated now.
        # With a *context*, the rules of that context run now and replace what was there.
        def errors(context : Symbol? = nil) : ::CQL::Errors
          if context.nil? && (stored = @cql_errors)
            return stored
          end
          run_validations(context, fresh: true)
        end

        # Runs the rules into new errors (*fresh*) or into those `reset_errors` started, as `save` does so that
        # errors its `before_validation` callbacks added are kept.
        private def run_validations(context : Symbol?, fresh : Bool) : ::CQL::Errors
          cql_normalize_attributes!
          errors = (fresh ? nil : @cql_errors) || reset_errors
          context ||= default_validation_context
          conditions = cql_rule_conditions(context)
          errors.concat(cql_validation_errors(context, conditions))
          cql_uniqueness_validations(conditions)
          cql_method_validations(context)
          errors
        end

        private def reset_errors : ::CQL::Errors
          @cql_errors = ::CQL::Errors.new
        end

        macro finished
          create_validator
        end
      end
    end
  end
end

# After `Validations::Error`, which `CQL::Errors` enumerates.
require "./errors"
