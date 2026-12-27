module CQL
  module ActiveRecord
    module Identifyable
      # One part of a composite key read as *type*: integers converted to its width, UUID text parsed; nil when it
      # cannot be one.
      def self.key_part(type : K.class, value) : K? forall K
        {% if K < Int %}
          value.is_a?(Int) ? K.new(value) : nil
        {% elsif K == UUID %}
          return value if value.is_a?(UUID)
          return nil unless value.is_a?(String)
          begin
            UUID.new(value)
          rescue ArgumentError
            nil
          end
        {% else %}
          value.as?(K)
        {% end %}
      end

      macro included
        # The key a stored *value* stands for (a join row's foreign key, say), or nil when it is none.
        # Integers are converted to the key's width and UUID text is parsed.
        def self.id_from(value) : Pk?
          {% if Pk == UUID %}
            return value.as?(UUID) unless value.is_a?(String)
            begin
              UUID.new(value)
            rescue ArgumentError
              nil
            end
          {% elsif Pk < Int %}
            value.is_a?(Int) ? Pk.new(value) : nil
          {% elsif Pk < Tuple %}
            # Each part as its column's type, as a one-column key is read: `{7, 1}` is `{7_i64, 1}`
            return nil unless value.is_a?(Tuple) && value.size == {{Pk.type_vars.size}}
            parts = value.to_a
            {% for type, index in Pk.type_vars %}
              part{{index}} = CQL::ActiveRecord::Identifyable.key_part({{type}}, parts[{{index}}])
              return nil if part{{index}}.nil?
            {% end %}
            { {% for type, index in Pk.type_vars %} part{{index}}.not_nil!, {% end %} }
          {% else %}
            value.as?(Pk)
          {% end %}
        end

        # :nodoc:
        # Takes the key the record's row has now as its `id`; only a composite key needs it (see below).
        def _cql_loaded! : Nil
        end

        {% if Pk < Tuple %}
          # A composite key: the key columns are the model's own properties (`primary_key_value`), declared with
          # `db_context ..., primary_key: [...]`. `id` is the key of the record's row: nil until the record is read
          # or inserted, and the key it had then until a save writes new key values.
          @[DB::Field(ignore: true)]
          @[JSON::Field(ignore: true)]
          @[YAML::Field(ignore: true)]
          @_cql_key : Pk? = nil

          # The key of the record's row, nil while it has none.
          def id : Pk?
            @_cql_key
          end

          # The key of the record's row; raises `NilAssertionError` while it has none.
          def id! : Pk
            @_cql_key.not_nil!
          end

          # Same as `id`.
          def id? : Pk?
            @_cql_key
          end

          # Sets the key's properties to *id* and takes it as the key of the record's row.
          def id=(id : Pk)
            self.primary_key_value = id
            @_cql_key = id
          end

          # :nodoc:
          # The key of the record's row. CQL reads a record's key here and not by `id`, which is a column's own
          # value on a model that declares `property id` for a key column of that name.
          def _cql_key : Pk?
            @_cql_key
          end

          # The record no longer has a row (deleted, or its insert rolled back); its key's values stay.
          protected def clear_id!
            @_cql_key = nil
          end

          # :nodoc:
          # Marks a composite-key model for generic code (`T.has_method?`), which cannot read constants of a model
          # that has subclasses.
          protected def _cql_composite_key : Nil
          end

          # :nodoc:
          # The row now has the key's current values (read from the database, or written by a save).
          def _cql_loaded! : Nil
            @_cql_key = primary_key_value
          end

          # :nodoc:
          # Whether *rows* selects a row other than this record's; two rows tell, as one at most is its own. The
          # database may store a key less precisely than the record holds it (a time's fraction), so a key that differs
          # is compared again with the record's own as stored.
          protected def _cql_other_row?(rows) : Bool
            others = rows.limit(2)._key_tuples(as: Pk).reject { |key| key == _cql_key }
            return false if others.empty?
            stored = _cql_stored_key
            others.any? { |key| key != stored }
          end

          # The key of the record's row as the database gives it, nil while it has none.
          private def _cql_stored_key : Pk?
            return unless key = _cql_key
            row = CQL::ActiveRecord::DefaultScope.skip { persistence_model.query }.where_primary_key(key)
            cql_on_record_shard { row._key_tuples(as: Pk) }.first?
          end
        {% elsif Pk == UUID %}
          # For UUID primary keys, store as String internally for DB compatibility
          # but expose as UUID for type safety
          @[DB::Field(key: "id", converter: CQL::UUIDStorageConverter)]
          @_id_storage : String? = nil

          def id : UUID?
            @_id_storage.try { |s| UUID.new(s) }
          end

          def id! : UUID
            UUID.new(@_id_storage.not_nil!)
          end

          def id=(id : UUID)
            @_id_storage = id.to_s
          end

          def id? : UUID?
            @_id_storage.try { |s| UUID.new(s) }
          end

          # Clear the ID (used after deletion)
          protected def clear_id!
            @_id_storage = nil
          end
        {% else %}
          @id : Pk? = nil

          # The record's ID, nil until it is saved
          # - **@return** [Pk?] The ID
          #
          # **Example** Getting the ID of a record
          #
          # ```
          # User.new("Alice", "alice@example.com").id # => nil
          # ```
          def id : Pk?
            @id
          end

          # The record's ID; raises `NilAssertionError` when it has none
          # - **@return** [Pk] The ID
          #
          # **Example** Getting the ID of a saved record
          #
          # ```
          # user.save
          # user.id!
          # ```
          def id! : Pk
            @id.not_nil!
          end

          # Set the record's ID
          # - **@param** id [Pk] The ID
          #
          # **Example** Setting the ID of a record
          #
          # ```
          # user.id = 1
          # ```
          def id=(id : Pk)
            @id = id
          end

          # Same as `id`: the record's ID, nil until it is saved
          # - **@return** [Pk?] The ID
          #
          # **Example** Getting the ID of a record
          #
          # ```
          # User.new("Alice", "alice@example.com").id? # => nil
          # ```
          def id? : Pk?
            @id
          end

          # Clear the ID (used after deletion)
          protected def clear_id!
            @id = nil
          end
        {% end %}

        {% unless Pk < Tuple %}
          # :nodoc:
          # The key of the record's row, nil while it has none.
          def _cql_key : Pk?
            id
          end

          # :nodoc:
          # Whether *rows* selects a row other than this record's; two rows tell, as one at most is its own.
          protected def _cql_other_row?(rows) : Bool
            rows.limit(2).ids(as: typeof(_cql_key!)).any? { |other| other != _cql_key }
          end
        {% end %}

        # :nodoc:
        # As `_cql_key`; raises `NilAssertionError` while the record has no row.
        def _cql_key! : Pk
          _cql_key.not_nil!
        end

        # Two saved records are equal when they are of the same class and have the same primary key, whatever their
        # other attributes hold: a record and a copy read later compare equal. A record that is not saved has no
        # key to compare: it keeps the type's own equality (the same object for a class, the same values for a struct).
        def ==(other : self) : Bool
          mine, theirs = _cql_key, other._cql_key
          return super if mine.nil? || theirs.nil?
          self.class == other.class && mine == theirs
        end

        # Hashes a saved record by its class and primary key, as `==` compares it.
        def hash(hasher)
          key = _cql_key
          return super if key.nil?
          key.hash(self.class.hash(hasher))
        end
      end
    end
  end
end
