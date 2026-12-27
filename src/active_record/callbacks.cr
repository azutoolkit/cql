module CQL
  module ActiveRecord
    # The Callbacks module provides lifecycle hooks for Active Record models.
    # It allows you to execute code at specific points in the model's lifecycle,
    # similar to Rails ActiveRecord callbacks.
    #
    # **Features**:
    # - Before/after callbacks for validation, save, create, update and destroy, and around_* for save, create,
    #   update and destroy
    # - Halting the chain when a callback returns false (`save` then returns false)
    # - Several callbacks per event, run in declaration order
    # - A model subclass runs its parent's callbacks first, then its own; the parent never runs a subclass's
    #
    # **Example** Using the Callbacks module
    #
    # ```
    # class Member
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :users
    #
    #   property name : String = ""
    #   property email : String = ""
    #
    #   before_validation :normalize_email
    #   after_create :send_welcome_email
    #
    #   def initialize(@name : String = "", @email : String = "")
    #   end
    #
    #   private def normalize_email
    #     @email = @email.downcase.strip # any value but false continues the chain
    #   end
    #
    #   private def send_welcome_email
    #     puts "Welcome, #{@email}"
    #   end
    # end
    # ```
    module Callbacks
      # The callback lists, one constant per event. Each model class has its own (a subclass gets
      # empty ones from `inherited`), and a class runs its ancestors' callbacks before its own.
      EVENTS = %w[before_validation after_validation before_save after_save before_create after_create
        before_update after_update before_destroy after_destroy after_commit after_rollback]

      # The events whose callbacks take `on: :create | :update`: they run for both kinds of save.
      CONTEXT_EVENTS = %w[before_validation after_validation before_save after_save around_save]

      # The events that run once the transaction around the write ended; they take `on: :create | :update | :destroy`.
      COMMIT_EVENTS = %w[after_commit after_rollback]

      # Callbacks that wrap the work of their event: the method yields to run it, and not yielding stops it.
      AROUND_EVENTS = %w[around_save around_create around_update around_destroy]

      macro included
        {% for event in ::CQL::ActiveRecord::Callbacks::EVENTS + ::CQL::ActiveRecord::Callbacks::AROUND_EVENTS %}
          {{ event.upcase.id }} = [] of Nil
        {% end %}

        macro inherited
          {% for event in ::CQL::ActiveRecord::Callbacks::EVENTS + ::CQL::ActiveRecord::Callbacks::AROUND_EVENTS %}
            {{ event.upcase.id }} = [] of Nil
          {% end %}
        end

        # Whether the model declares before_destroy, after_destroy or around_destroy callbacks, or after_commit /
        # after_rollback ones that run for a destroy. Bulk deletes load and delete record by record only then, so
        # the callbacks run.
        def self.destroy_callbacks? : Bool
          \{{ ([@type] + @type.ancestors).any? { |type| !type.module? && type.has_constant?(:BEFORE_DESTROY) && (!(type.constant(:BEFORE_DESTROY).empty? && type.constant(:AFTER_DESTROY).empty? && type.constant(:AROUND_DESTROY).empty?) || (type.constant(:AFTER_COMMIT) + type.constant(:AFTER_ROLLBACK)).any? { |callback| callback[1][:on].nil? || callback[1][:on] == :destroy }) } }}
        end

        # :nodoc:
        # Queues the `after_rollback` callbacks of a write of *context* (`:create`, `:update`, `:destroy`) for a
        # rollback of the transaction `save` or `delete!` opened; called just before the write (inside the around
        # callbacks), so a write or an after_* callback that raises reaches them.
        private def watch_rollback(context : Symbol) : Nil
          \{% if ([@type] + @type.ancestors).any? { |type| !type.module? && type.has_constant?(:AFTER_ROLLBACK) && !type.constant(:AFTER_ROLLBACK).empty? } %}
            record = self
            persistence_schema.on_rollback_callback { record.run_callbacks(:after_rollback, context) }
          \{% end %}
        end

        # :nodoc:
        # Queues the `after_commit` callbacks of a write of *context* for the outermost commit, or runs them at once
        # when no transaction is open; called last, once the after_* callbacks ran. A deleted record has no id any
        # more: *destroyed_id* gives it back while the callbacks run.
        private def watch_commit(context : Symbol, destroyed_id : Pk? = nil) : Nil
          \{% if ([@type] + @type.ancestors).any? { |type| !type.module? && type.has_constant?(:AFTER_COMMIT) && !type.constant(:AFTER_COMMIT).empty? } %}
            record = self
            persistence_schema.on_commit do
              if (deleted_id = destroyed_id) && record._cql_key.nil?
                record.id = deleted_id
                begin
                  record.run_callbacks(:after_commit, context)
                ensure
                  record.clear_id!
                end
              else
                record.run_callbacks(:after_commit, context)
              end
            end
          \{% end %}
        end

        {% for event in ::CQL::ActiveRecord::Callbacks::EVENTS + ::CQL::ActiveRecord::Callbacks::AROUND_EVENTS %}
          # Registers a method to run on `{{ event.id }}`. Returning `false` from a `before_*` callback
          # stops the operation. `if:` and `unless:` name a method that decides whether it runs{% if ::CQL::ActiveRecord::Callbacks::CONTEXT_EVENTS.includes?(event) %}; `on: :create` or
          # `on: :update` runs it for that kind of save only{% elsif ::CQL::ActiveRecord::Callbacks::COMMIT_EVENTS.includes?(event) %}; `on: :create`,
          # `on: :update` or `on: :destroy` runs it for that kind of write only{% end %}.
          #
          # ```
          # {{ event.id }} :method_name, if: :condition?
          # ```
          macro {{ event.id }}(method, **options)
            \{% for key, value in options %}
              {% takes_on = (::CQL::ActiveRecord::Callbacks::CONTEXT_EVENTS + ::CQL::ActiveRecord::Callbacks::COMMIT_EVENTS).includes?(event) %}
              \{% unless ({{ takes_on ? %w[if unless on] : %w[if unless] }}).includes?(key.stringify) %}
                \{{ raise "CQL callback error in #{@type}: `{{ event.id }} #{method}` takes {{ (takes_on ? "if:, unless: and on:" : "if: and unless:").id }}, not `#{key}:`." }}
              \{% end %}
              {% contexts = ::CQL::ActiveRecord::Callbacks::COMMIT_EVENTS.includes?(event) ? [:create, :update, :destroy] : [:create, :update] %}
              \{% if key.stringify == "on" && !(value.is_a?(SymbolLiteral) && {{ contexts }}.includes?(value)) %}
                \{{ raise "CQL callback error in #{@type}: `on:` for `{{ event.id }} #{method}` must be {{ contexts.map(&.stringify).join(", ").gsub(/, (?=[^,]*$)/, " or ").id }}, got #{value}." }}
              \{% elsif key.stringify != "on" && !value.is_a?(SymbolLiteral) %}
                \{{ raise "CQL callback error in #{@type}: `#{key}:` for `{{ event.id }} #{method}` must name a method, such as :published?, got #{value}." }}
              \{% end %}
            \{% end %}
            {% if ::CQL::ActiveRecord::Callbacks::AROUND_EVENTS.includes?(event) %}
              \{% helper = "__cql_{{ event.id }}_#{@type.name.gsub(/\W/, "_").underscore.id}_#{@type.constant({{ event.upcase }}).size}".id %}
              \{% @type.constant({{ event.upcase }}) << {method, options, helper} %}

              # :nodoc:
              private def \{{ helper }}(context : Symbol?, &) : Nil
                \{% if options.empty? %}
                  \{{ method.id }} { yield }
                \{% else %}
                  if \{% if options[:on] %}(context.nil? || context == \{{ options[:on] }}) && \{% end %}\{% if options[:if] %}!!\{{ options[:if].id }} && \{% end %}\{% if options[:unless] %}!\{{ options[:unless].id }} && \{% end %}true
                    \{{ method.id }} { yield }
                  else
                    yield
                  end
                \{% end %}
              end
            {% else %}
              \{% @type.constant({{ event.upcase }}) << {method, options} %}
            {% end %}
          end
        {% end %}

        # Runs the callbacks registered for *type*, the ancestors' first, in declaration order, skipping those
        # whose `if:` / `unless:` say not to or whose `on:` is not *context* (`:create` or `:update`; without a
        # context, `on:` callbacks run too); returns `false` as soon as one returns `false`.
        #
        # ```
        # user.run_callbacks(:before_save, :create)
        # ```
        def run_callbacks(type : Symbol, context : Symbol? = nil) : Bool
          \{% begin %}
          \{% chain = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:BEFORE_SAVE) } %}
          case type
          \{% for event in ::CQL::ActiveRecord::Callbacks::EVENTS %}
          when :\{{ event.id }}
            \{% methods = [] of Nil %}
            \{% for index in (1..chain.size) %}
              \{% methods = methods + chain[chain.size - index].constant(event.upcase) %}
            \{% end %}
            \{% for callback in methods.uniq %}
              \{% options = callback[1] %}
              if \{% if options[:on] %}(context.nil? || context == \{{ options[:on] }}) && \{% end %}\{% if options[:if] %}\{{ options[:if].id }} && \{% end %}\{% if options[:unless] %}!\{{ options[:unless].id }} && \{% end %}true
                return false if self.\{{ callback[0].id }} == false
              end
            \{% end %}
          \{% end %}
          end
          \{% end %}
          true
        end

        # Runs the block inside the `around_*` callbacks registered for *type* (`:around_save`, `:around_create`,
        # `:around_update`, `:around_destroy`), the ancestors' outermost, each checked for `if:` / `unless:` /
        # `on:` as `run_callbacks` does. Each method yields to run the rest; `false` when one did not yield, so the
        # block did not run.
        #
        # ```
        # user.run_around_callbacks(:around_save) { puts "inside" }
        # ```
        def run_around_callbacks(type : Symbol, context : Symbol? = nil, &) : Bool
          case type
          when :around_save    then cql_run_around_save(context) { yield }
          when :around_create  then cql_run_around_create(context) { yield }
          when :around_update  then cql_run_around_update(context) { yield }
          when :around_destroy then cql_run_around_destroy(context) { yield }
          else
            raise ArgumentError.new("#{type.inspect} is not an around event: use :around_save, :around_create, :around_update or :around_destroy")
          end
        end

        {% for event in ::CQL::ActiveRecord::Callbacks::AROUND_EVENTS %}
          # :nodoc:
          # One method per event, so the block is inlined once per callback (a `case` over the callbacks would copy
          # it once per branch, at every level).
          private def cql_run_{{ event.id }}(context : Symbol? = nil, &) : Bool
            ran = false
            \{% begin %}
            \{% chain = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:AROUND_SAVE) } %}
            \{% callbacks = [] of Nil %}
            \{% for index in (1..chain.size) %}
              \{% callbacks = callbacks + chain[chain.size - index].constant({{ event.upcase }}) %}
            \{% end %}
            \{% for callback in callbacks %}
              \{{ callback[2] }}(context) do
            \{% end %}
            yield
            ran = true
            \{% for callback in callbacks %}
              end
            \{% end %}
            \{% end %}
            ran
          end
        {% end %}

        # Run the destroy callbacks in order
        # - **@return** [Bool] Whether all callbacks completed successfully
        def run_destroy_callbacks : Bool
          run_callbacks(:before_destroy)
        end

        # Run the after destroy callbacks
        # - **@return** [Bool] Whether all callbacks completed successfully
        def run_after_destroy_callbacks : Bool
          run_callbacks(:after_destroy)
        end
      end
    end
  end
end
