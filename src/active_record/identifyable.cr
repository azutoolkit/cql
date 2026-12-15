module CQL
  module ActiveRecord
    module Identifyable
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
          {% else %}
            value.as?(Pk)
          {% end %}
        end

        {% if Pk == UUID %}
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

        # Two saved records are equal when they are of the same class and have the same primary key, whatever their
        # other attributes hold: a record and a copy read later compare equal. A record that is not saved has no
        # key to compare: it keeps the type's own equality (the same object for a class, the same values for a struct).
        def ==(other : self) : Bool
          mine, theirs = id, other.id
          return super if mine.nil? || theirs.nil?
          self.class == other.class && mine == theirs
        end

        # Hashes a saved record by its class and primary key, as `==` compares it.
        def hash(hasher)
          key = id
          return super if key.nil?
          key.hash(self.class.hash(hasher))
        end
      end
    end
  end
end
