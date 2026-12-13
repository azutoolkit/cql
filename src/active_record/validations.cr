require "../exceptions"

module CQL
  module ActiveRecord
    module Validations
      alias AllNumbers = Int32 | Int64 | UInt32 | UInt64 | Float32 | Float64?

      struct Error
        getter :field, :message

        def initialize(@field : Symbol, @message : String)
        end
      end

      class Errors
        @errors = Array(Error).new

        forward_missing_to @errors

        def messages
          @errors.map &.message
        end
      end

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
      end

      macro use(*validators)
        {% for validator in validators %}
        {% @type.constant(:SCHEMA_VALIDATORS) << validator %}
        {% end %}
      end

      macro validate(attribute, **options)
        {% valid_predicates = %w[eq exclude gt gte in lt lte match size presence required confirmation accept] %}
        {% for predicate, expected_value in options %}
          {% unless ["message", "on"].includes?(predicate.stringify) || valid_predicates.includes?(predicate.stringify) %}
            {{ raise "CQL validation error in #{@type}: unsupported predicate `#{predicate}` for `#{attribute}`. Supported predicates: #{valid_predicates.join(", ")}." }}
          {% end %}
        {% end %}
        {% if options[:on] && !options[:on].is_a?(SymbolLiteral) %}
          {{ raise "CQL validation error in #{@type}: `on:` for `#{attribute}` must be a symbol such as :create or :update, got #{options[:on]}." }}
        {% end %}
        {% @type.constant(:SCHEMA_VALIDATIONS) << {attribute, options} %}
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
        {% for index in (1..chain.size) %}
          {% all_validations = all_validations + chain[chain.size - index].constant(:SCHEMA_VALIDATIONS) %}
          {% all_validators = all_validators + chain[chain.size - index].constant(:SCHEMA_VALIDATORS) %}
        {% end %}
        {% all_validators = all_validators.uniq %}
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
        private def cql_validation_errors(context : Symbol?)
          Validator.validate(self, context)
        end

        class Validator
          def self.validate(instance : {{type_validator}}, context : Symbol? = nil)
            rules = Array(Constraint | CustomValidator).new
            validations(rules, instance, context)
            rules.reduce([] of Error) do |errors, rule|
              errors + rule.valid?
            end
          end

          private def self.validations(rules, instance, context : Symbol?)
            {% for validator in all_validators %}
            rules << {{validator}}.new(instance)
            {% end %}

            rules << Constraint.new do |rule, errors|
              {% for validation in all_validations %}
                {% name = validation[0] %}
                {% options = validation[1] %}
                if ::CQL::ActiveRecord::Validations.applies?({{options[:on]}}, context)
                  {% for predicate, expected_value in options %}
                    {% if !["message", "on"].includes?(predicate.stringify) %}
                      {% if predicate.stringify == "confirmation" %}
                      unless rule.confirmation?(instance.{{name.id}}, instance.{{expected_value.id}})
                        errors << Error.new(:{{name.id}}, {{options[:message] || "#{name.id} confirmation doesn't match"}})
                      end
                      {% else %}
                      unless rule.{{predicate.id}}?(instance.{{name.id}}, {{expected_value}})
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
                        errors << Error.new(:{{name.id}}, {{options[:message] || default_msg}})
                      end
                      {% end %}
                    {% end %}
                  {% end %}
                end
              {% end %}
            end
          end
        end
      end

      macro included
        SCHEMA_VALIDATORS  = [] of Nil
        SCHEMA_VALIDATIONS = [] of Nil

        # A subclass declares its own rules and gets its own `Validator`, which also checks the parent's.
        macro inherited
          SCHEMA_VALIDATORS  = [] of Nil
          SCHEMA_VALIDATIONS = [] of Nil

          macro finished
            create_validator
          end
        end

        # Check if the record is valid
        # @param context [Symbol?] Optional validation context
        # @return [Bool] True if valid, false otherwise
        def valid?(context : Symbol? = nil)
          errors(context).empty?
        end

        # Validate the record and raise an exception if invalid
        # @param context [Symbol?] Optional validation context
        # @raise [ValidationError] If the record is invalid
        # @return [Bool] True if valid
        def validate!(context : Symbol? = nil)
          errs = errors(context)
          errs.empty? || raise ValidationError.new(errs)
        end

        # Get validation errors. Rules declared with `on:` run only in that context; without a
        # context, `default_validation_context` picks it.
        # @param context [Symbol?] Optional validation context
        # @return [Array(Error)] Array of validation errors
        def errors(context : Symbol? = nil)
          cql_validation_errors(context || default_validation_context)
        end

        macro finished
          create_validator
        end
      end
    end
  end
end
