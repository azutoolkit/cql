module CQL
  module ActiveRecord
    module Attributes
      # :nodoc:
      # Raises where the record's database would not hand one of its decimals back as written; *only*
      # narrows the check to those columns. Called before a record is inserted or updated, never when
      # one is read.
      def ensure_exact_decimals!(only : Enumerable(Symbol)? = nil) : Nil
        {% for ivar in @type.instance_vars %}
          {% ivar_type = ivar.type.resolve %}
          {% if ivar_type.stringify == "BigDecimal" || (ivar_type.union? && ivar_type.union_types.any? { |union_type| union_type.stringify == "BigDecimal" }) %}
            {% if !ivar.annotation(DB::Field) || !ivar.annotation(DB::Field).named_args[:ignore] %}
              # A generated decimal is read, never written: there is nothing to refuse
              if (only.nil? || only.includes?(attribute_key({{ ivar.id }}))) && !persistence_table.try(&.generated_column?(attribute_key({{ ivar.id }})))
                @{{ ivar.id }}.try { |decimal| persistence_schema.dialect.bind_decimal(decimal) }
              end
            {% end %}
          {% end %}
        {% end %}
      end

      # The record's attributes, keyed by column name
      # - **@return** [Hash(Symbol, DB::Any)] The attributes
      #
      # **Example** Fetching the record's attributes
      #
      # ```
      # user.attributes[:name] # => "Alice"
      # ```
      def attributes
        hash = Hash(Symbol, DB::Any).new
        {% for ivar in @type.instance_vars %}
          {% if !ivar.annotation(DB::Field) || !ivar.annotation(DB::Field).named_args[:ignore] %}
            {% ivar_type = ivar.type.resolve %}
            {% is_uuid = ivar_type == UUID || (ivar_type.union? && ivar_type.union_types.any? { |union_type| union_type == UUID }) %}
            {% is_decimal = ivar_type.stringify == "BigDecimal" || (ivar_type.union? && ivar_type.union_types.any? { |union_type| union_type.stringify == "BigDecimal" }) %}
            {% is_enum = ivar_type < Enum || (ivar_type.union? && ivar_type.union_types.any? { |union_type| union_type < Enum }) %}
            {% is_json = ivar_type == JSON::Any || (ivar_type.union? && ivar_type.union_types.any? { |union_type| union_type == JSON::Any }) %}
            {% if is_json %}
              # A document is written as its JSON text
              _val = @{{ ivar.id }}
              hash[attribute_key({{ ivar.id }})] = _val.nil? ? nil : _val.to_json
            {% elsif is_enum %}
              # A member's name in a text column, its number otherwise (`CQL::EnumStorage`)
              _val = @{{ ivar.id }}
              hash[attribute_key({{ ivar.id }})] = _val.nil? ? nil : CQL::EnumStorage.value(_val, persistence_table.try(&.columns[attribute_key({{ ivar.id }})]?))
            {% elsif is_uuid %}
              # Convert UUID to String for DB::Any compatibility
              _val = @{{ ivar.id }}
              hash[attribute_key({{ ivar.id }})] = _val.nil? ? nil : _val.to_s
            {% elsif is_decimal %}
              {% unless CQL.has_constant?(:Decimal) && CQL::Decimal.class.has_method?(:text) %}
                {% raise "#{@type}##{ivar.name} is a BigDecimal: add `require \"cql/decimal\"` to read and write exact decimals" %}
              {% end %}
              # A decimal travels as the dialect binds it: its text, a number on SQLite
              _val = @{{ ivar.id }}
              hash[attribute_key({{ ivar.id }})] = _val.nil? ? nil : persistence_schema.dialect.decimal_parameter(_val)
            {% else %}
              hash[attribute_key({{ ivar.id }})] = @{{ ivar.id }}
            {% end %}
          {% end %}
        {% end %}
        hash
      end

      # :nodoc:
      # `attributes` without the columns the database computes: what an insert or update sends.
      def writable_attributes : Hash(Symbol, DB::Any)
        without_generated(attributes)
      end

      # :nodoc:
      def without_generated(attrs : Hash(Symbol, DB::Any)) : Hash(Symbol, DB::Any)
        table = persistence_table || return attrs
        return attrs if attrs.each_key.none? { |name| table.generated_column?(name) }
        attrs.reject { |name, _| table.generated_column?(name) }
      end

      private def persistence_table : CQL::Table?
        model = persistence_model
        model.schema.tables[model.table]?
      end

      # Set the record's attributes from a hash
      # - **@param** attrs [Hash(Symbol, DB::Any)] The attributes to set
      # - **@return** [Nil]
      #
      # **Example** Setting the record's attributes
      #
      # ```
      # user.attributes({:name => "Alice", :email => "alice@example.com"} of Symbol => DB::Any)
      # ```
      #
      # The primary key is not assigned: mass assignment must not re-point a record at another row.
      # Set it with `id=`. A composite key's columns are ordinary properties and are assigned: the next save moves
      # the row to the new key (the record's `id` still names the row it has).
      def attributes(attrs : Hash(Symbol, DB::Any))
        attrs.each { |key, value| assign_attribute(key, value, with_primary_key: false) }
      end

      # Set the record's attributes from a hash
      # - **@param** attrs [Hash(Symbol, DB::Any)] The attributes to set
      # - **@return** [Nil]
      #
      # **Example** Setting the record's attributes
      #
      # ```
      # user.attributes(name: "Alice", email: "alice@example.com")
      # ```
      #
      # Like `attributes(Hash)`, this never assigns the primary key.
      def attributes(**attrs)
        CQL::ActiveRecord::ColumnCheck.keys!({{@type}}, attrs, CQL::ActiveRecord::ColumnCheck::Assignable)
        attrs.each { |key, value| assign_attribute(key, value, with_primary_key: false) }
      end

      # :nodoc:
      # Puts back values the record's row holds (after a write, `reload!`, `restore_attributes`): unlike `attributes`,
      # it does not run normalizers, so a row stored before one existed keeps its spelling in memory too.
      def cql_assign_stored(attrs : Hash(Symbol, DB::Any)) : Nil
        attrs.each { |key, value| assign_attribute(key, value, with_primary_key: false, normalize: false) }
      end

      # Sets attributes including the primary key, for `from_hash` on trusted data.
      protected def _assign_attributes_with_primary_key(attrs : Hash(Symbol, DB::Any)) : Nil
        attrs.each { |key, value| assign_attribute(key, value, with_primary_key: true) }
      end

      # Expands to the key an instance variable is read and written under: its `DB::Field` key when
      # it has one, so the primary key storage answers to its column name, else its own name.
      private macro attribute_key(ivar_name)
        {% ivar = @type.instance_vars.find { |var| var.name == ivar_name.id } %}
        {% db_field = ivar.annotation(DB::Field) %}
        :{{ db_field && db_field[:key] ? db_field[:key].id : ivar.name }}
      end

      # A number of another width is converted instead of dropped: any integer into an integer
      # attribute (`OverflowError` when it does not fit), an integer or `Float32` into a `Float64` one,
      # a stored name or number into an enum attribute, and well-formed UUID text into a UUID one.
      private macro assign_converted_number(ivar, type)
        {% kind = type.resolve %}
        {% if kind < Int %}
          @{{ivar}} = {{kind}}.new(value) if value.is_a?(Int)
        {% elsif kind == Float64 %}
          @{{ivar}} = value.to_f64 if value.is_a?(Int) || value.is_a?(Float32)
        {% elsif kind.stringify == "BigDecimal" %}
          if value.is_a?(String) || value.is_a?(Int) || value.is_a?(Float)
            CQL::Decimal.read(value).try { |decimal| @{{ivar}} = decimal }
          end
        {% elsif kind == UUID %}
          # A UUID as a key binds it: text
          value.as?(String).try { |text| canonical_uuid?(text) }.try { |text| @{{ivar}} = UUID.new(text) }
        {% elsif kind == JSON::Any %}
          # A document's stored text; text that is not JSON is dropped, as a value of another type is
          if value.is_a?(String)
            begin
              @{{ivar}} = JSON.parse(value)
            rescue JSON::ParseException
            end
          end
        {% elsif kind < Enum %}
          # A stored name or number; one the enum does not have is dropped, as a value of another type is
          CQL::EnumStorage.member?({{kind}}, value).try { |member| @{{ivar}} = member }
        {% end %}
      end

      private def assign_attribute(key : Symbol, value, *, with_primary_key : Bool, normalize : Bool = true) : Nil
        {% for ivar in @type.instance_vars.reject { |var| %w[cql_readonly cql_strict_loading].includes?(var.name.stringify) } %}
          {% primary_key_storage = ivar.name.stringify == "id" || ivar.name.stringify == "_id_storage" %}
          if key == attribute_key({{ivar.id}}){% if primary_key_storage %} && (with_primary_key || composite_key_column?(key)){% end %}
            {% if ivar.name.stringify == "_id_storage" %}
              # A UUID key is stored as text, so only a well-formed UUID may reach it
              if value.is_a?(String) && (uuid_text = canonical_uuid?(value))
                @{{ivar.id}} = uuid_text
              end
            {% elsif ivar.type.resolve.nilable? %}
              # Handle nilable types - check if value matches the non-nil type or is nil
              {% non_nil_type = ivar.type.resolve.union_types.find { |kind| kind != Nil } %}
              if value.nil?
                @{{ivar.id}} = nil
              elsif value.is_a?({{non_nil_type}})
                @{{ivar.id}} = value.as({{non_nil_type}})
              else
                assign_converted_number({{ivar.id}}, {{non_nil_type}})
              end
            {% else %}
              # Handle non-nilable types normally
              if value.is_a?({{ivar.type}})
                @{{ivar.id}} = value
              else
                assign_converted_number({{ivar.id}}, {{ivar.type}})
              end
            {% end %}
          end
        {% end %}
        cql_normalize_assigned(key) if normalize
      end

      # A composite key's columns are assigned like any other (see `attributes`), also one named `id`. An `id` that is
      # not of the key stays protected.
      private def composite_key_column?(name : Symbol) : Bool
        self.class.composite_primary_key? && self.class.primary_key_columns.includes?(name)
      end

      # Uses `UUID.new` because `UUID.parse?` is newer than the oldest Crystal this shard supports.
      private def canonical_uuid?(text : String) : String?
        UUID.new(text).to_s
      rescue ArgumentError
        nil
      end
    end
  end
end
