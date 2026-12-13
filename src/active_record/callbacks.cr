module CQL
  module ActiveRecord
    # The Callbacks module provides lifecycle hooks for Active Record models.
    # It allows you to execute code at specific points in the model's lifecycle,
    # similar to Rails ActiveRecord callbacks.
    #
    # **Features**:
    # - Before/after callbacks for validation, save, create, update and destroy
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
        before_update after_update before_destroy after_destroy]

      macro included
        {% for event in ::CQL::ActiveRecord::Callbacks::EVENTS %}
          {{ event.upcase.id }} = [] of Symbol
        {% end %}

        macro inherited
          {% for event in ::CQL::ActiveRecord::Callbacks::EVENTS %}
            {{ event.upcase.id }} = [] of Symbol
          {% end %}
        end

        # Whether the model declares before_destroy or after_destroy callbacks. Bulk deletes
        # load and delete record by record only then, so the callbacks run.
        def self.destroy_callbacks? : Bool
          \{{ ([@type] + @type.ancestors).any? { |type| !type.module? && type.has_constant?(:BEFORE_DESTROY) && !(type.constant(:BEFORE_DESTROY).empty? && type.constant(:AFTER_DESTROY).empty?) } }}
        end

        {% for event in ::CQL::ActiveRecord::Callbacks::EVENTS %}
          # Registers a method to run on `{{ event.id }}`. Returning `false` from a `before_*` callback
          # stops the operation.
          #
          # ```
          # {{ event.id }} :method_name
          # ```
          macro {{ event.id }}(method)
            \{% @type.constant({{ event.upcase }}) << method %}
          end
        {% end %}

        # Runs the callbacks registered for *type*, the ancestors' first, in declaration order;
        # returns `false` as soon as one returns `false`.
        #
        # ```
        # user.run_callbacks(:before_save)
        # ```
        def run_callbacks(type : Symbol) : Bool
          \{% begin %}
          \{% chain = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:BEFORE_SAVE) } %}
          case type
          \{% for event in ::CQL::ActiveRecord::Callbacks::EVENTS %}
          when :\{{ event.id }}
            \{% methods = [] of Nil %}
            \{% for index in (1..chain.size) %}
              \{% methods = methods + chain[chain.size - index].constant(event.upcase) %}
            \{% end %}
            \{% for method in methods.uniq %}
              return false if self.\{{ method.id }} == false
            \{% end %}
          \{% end %}
          end
          \{% end %}
          true
        end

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
