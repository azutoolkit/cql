module CQL
  module ActiveRecord
    # Typed accessors for keys of a JSON document property (`JSON::Any` or `JSON::Any?`):
    #
    # ```
    # property settings : JSON::Any?
    # store_accessor :settings, theme : String = "light", font_size : Int32?
    #
    # user.theme           # => "light" while the document has no "theme"
    # user.font_size = 14  # writes {"font_size": 14} into settings
    # user.font_size = nil # removes the key
    # ```
    #
    # A key whose stored value is missing, null or of another type reads as the default (nil for a nilable accessor
    # without one). Supported types: `String`, `Int32`, `Int64`, `Float64`, `Bool`, `JSON::Any`, each optionally
    # nilable. A setter assigns a new document through the property's setter, so dirty tracking and `normalizes` see it.
    module Store
      # :nodoc:
      def self.wrap(value : String | Bool | JSON::Any) : JSON::Any
        value.is_a?(JSON::Any) ? value : JSON::Any.new(value)
      end

      # :nodoc:
      def self.wrap(value : Int32 | Int64) : JSON::Any
        JSON::Any.new(value.to_i64)
      end

      # :nodoc:
      def self.wrap(value : Float64) : JSON::Any
        JSON::Any.new(value)
      end

      # :nodoc:
      def self.read(value : JSON::Any?, type : String.class) : String?
        value.try(&.as_s?)
      end

      # :nodoc:
      def self.read(value : JSON::Any?, type : Int64.class) : Int64?
        value.try(&.as_i64?)
      end

      # :nodoc:
      def self.read(value : JSON::Any?, type : Int32.class) : Int32?
        value.try(&.as_i64?).try { |number| number.to_i32 if Int32::MIN <= number <= Int32::MAX }
      end

      # :nodoc:
      def self.read(value : JSON::Any?, type : Float64.class) : Float64?
        value.try { |any| any.as_f? || any.as_i64?.try(&.to_f64) }
      end

      # :nodoc:
      def self.read(value : JSON::Any?, type : Bool.class) : Bool?
        value.try(&.as_bool?)
      end

      # :nodoc:
      def self.read(value : JSON::Any?, type : JSON::Any.class) : JSON::Any?
        value.try { |any| any.raw.nil? ? nil : any }
      end

      # :nodoc:
      # A new document: *store* with *key* set to *value*, or with *key* removed when *value* is nil. A store that is
      # not an object starts empty. nil when removing a key the document does not hold, so a NULL store stays NULL.
      def self.with(store : JSON::Any?, key : String, value : JSON::Any?) : JSON::Any?
        hash = store.try(&.as_h?)
        if value.nil?
          return unless hash && hash.has_key?(key)
          updated = hash.dup
          updated.delete(key)
        else
          updated = hash.try(&.dup) || {} of String => JSON::Any
          updated[key] = value
        end
        JSON::Any.new(updated)
      end

      # Defines a getter and a setter for each accessor (`name : Type` or `name : Type = default`) over keys of the
      # JSON document property *store*. Declare it after that property.
      macro store_accessor(store, *accessors)
        {% unless @type.has_method?(store.id) && @type.has_method?("#{store.id}=") %}
          {% raise "CQL store_accessor error in #{@type}: `#{store.id}` has no property yet. Declare `property #{store.id} : JSON::Any?` before `store_accessor :#{store.id}, ...`." %}
        {% end %}
        {% names = accessors.map { |accessor| accessor.is_a?(TypeDeclaration) ? accessor.var.stringify : "" } %}
        {% for accessor in accessors %}
          {% unless accessor.is_a?(TypeDeclaration) %}
            {% raise "CQL store_accessor error in #{@type}: `#{accessor}` needs a type, as in `#{accessor} : String`." %}
          {% end %}
          {% name = accessor.var %}
          {% if @type.has_method?(name.stringify) || @type.has_method?("#{name}=") || names.select { |other| other == name.stringify }.size > 1 %}
            {% raise "CQL store_accessor error in #{@type}: `#{name}` is already a method of #{@type} or another accessor. Give the accessor another name." %}
          {% end %}
          {% kind = accessor.type.resolve %}
          {% base = kind.union? ? kind.union_types.reject { |type| type == Nil }.first : kind %}
          {% unless [String, Int32, Int64, Float64, Bool, JSON::Any].includes?(base) && (!kind.union? || (kind.nilable? && kind.union_types.size == 2)) %}
            {% raise "CQL store_accessor error in #{@type}: `#{name}` is a #{accessor.type}; use String, Int32, Int64, Float64, Bool or JSON::Any, optionally nilable." %}
          {% end %}
          {% if !kind.nilable? && accessor.value.is_a?(Nop) %}
            {% raise "CQL store_accessor error in #{@type}: `#{name} : #{accessor.type}` needs a default (`#{name} : #{accessor.type} = ...`) or a nilable type, since a document may not hold the key." %}
          {% end %}

          def {{ name }} : {{ accessor.type }}
            stored = @{{ store.id }}.try { |document| document.as_h?.try(&.[{{ name.stringify }}]?) }
            value = CQL::ActiveRecord::Store.read(stored, {{ base }})
            {% if accessor.value.is_a?(Nop) %}
              value
            {% else %}
              # A typed local, so a literal default autocasts (`visits : Int64 = 0`)
              fallback : {{ accessor.type }} = {{ accessor.value }}
              value.nil? ? fallback : value
            {% end %}
          end

          def {{ name }}=(value : {{ accessor.type }})
            stored = value.nil? ? nil : CQL::ActiveRecord::Store.wrap(value)
            CQL::ActiveRecord::Store.with(@{{ store.id }}, {{ name.stringify }}, stored).try { |document| self.{{ store.id }} = document }
          end
        {% end %}
      end
    end
  end
end
