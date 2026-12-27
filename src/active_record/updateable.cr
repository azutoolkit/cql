module CQL
  module ActiveRecord
    module Updateable
      macro included
        # An update of the row whose primary key (`primary_key_column`) is *id*.
        protected def self.update_of(id : Pk) : CQL::Update
          cql_sti_scoped(CQL::Update.new(schema).table(table)).where(primary_key_conditions(id))
        end

        # An update of the rows whose primary key is any of *ids*, already bound (`IdChunks.each`
        # yields them as `DB::Any`, UUIDs as text).
        protected def self.update_of(ids : Array(DB::Any)) : CQL::Update
          key = primary_key_expression
          cql_sti_scoped(CQL::Update.new(schema).table(table)).where { key.in(ids) }
        end

        # Commits the update of *id*'s row the block shapes, raising `RecordNotFound` when it matched no row (the
        # row was deleted, or its insert rolled back); the id stays out of the message, as a key can be PII.
        private def self.update_row!(id : Pk, & : CQL::Update -> CQL::Update) : DB::ExecResult
          result = (yield update_of(id)).commit
          return result if result.rows_affected > 0 || row_exists?(id)
          raise CQL::RecordNotFound.new("#{name}: the UPDATE matched no row (it was deleted, or its insert rolled back)")
        end

        # Whether *id*'s row exists, which a count of 0 does not rule out (MySQL counts changed rows, and a trigger
        # can skip the write). It matches the row as `update_of` does, by primary key without scopes such as
        # soft-delete, and locks it where the dialect can, to read the current row instead of a REPEATABLE READ
        # snapshot. Outside a transaction a row inserted with the key since the UPDATE still counts as existing.
        private def self.row_exists?(id : Pk) : Bool
          rows = QueryBuilder(self).from_model(self).where_primary_key(id)
          rows = rows.with_query(&.lock) if schema.dialect.supports_row_locks?
          rows.exists?
        end

        # Update a record by ID with given attributes
        # - **@param** id [Pk] The ID of the record
        # - **@param** attrs [Hash(Symbol, DB::Any)] The attributes to update
        #
        # **Example** Updating a record by ID
        #
        # ```
        # User.update!(1, {:active => true} of Symbol => DB::Any)
        # ```
        def self.update!(id : Pk, attrs : Hash(Symbol, DB::Any), context : CQL::ActiveRecord::BoundModel(self)? = nil)
          raise CQL::Error.new("No attributes to update") if attrs.empty?

          model = context || CQL::ActiveRecord::BoundModel(self).new
          table = model.schema.fetch_table(self.table, model: self.name)
          attrs.each do |key, value|
            column = table.columns[key]?
            raise table.unknown_column(key) unless column
            expected_type = column.strict_type
            is_nullable = column.null?
            if value.nil?
              unless is_nullable
                raise CQL::Error.new("Column #{key} cannot be null")
              end
            elsif value.class != expected_type
              raise CQL::Error.new("Invalid type for column #{key}: expected #{expected_type}, got #{value.class}")
            end
          end

          cql_update_writing_parents(model.binding, id, attrs) { model.update_row!(id, &.set(attrs)) }
        end

        # Update a record by ID with given fields
        # - **@param** id [Pk] The ID of the record
        # - **@param** attrs [NamedTuple] The fields to update
        #
        # **Example** Updating a record by ID
        #
        # ```
        # User.update!(1, active: true)
        # ```
        def self.update!(id : Pk, **attrs)
          CQL::ActiveRecord::ColumnCheck.keys!(self, attrs, CQL::ActiveRecord::ColumnCheck::Unjoined)
          raise CQL::Error.new("No attributes to update") if attrs.empty?

          table = self.schema.fetch_table(self.table, model: self.name)
          attrs.each do |key, value|
            column = table.columns[key]?
            raise table.unknown_column(key) unless column
            expected_type = column.strict_type
            is_nullable = column.null?
            if value.nil?
              unless is_nullable
                raise CQL::Error.new("Column #{key} cannot be null")
              end
            elsif !value.is_a?(Enum) && value.class != expected_type # an enum member is bound as its column stores it
              raise CQL::Error.new("Invalid type for column #{key}: expected #{expected_type}, got #{value.class}")
            end
          end

          cql_update_writing_parents(nil, id, cql_bindings(attrs)) { update_row!(id, &.set(**cql_normalized(attrs))) }
        end

        # Write every column of a saved record to its row, without validations or callbacks
        # - **@param** record [{{@type.id}}] The record to update
        # - **@return** [{{@type.id}}] The record
        #
        # **Example** Updating a record
        #
        # ```
        # bob = User.find!(1)
        # bob.name = "Bob"
        # User.update!(bob)
        # ```
        def self.update!(record : self)
          record.check_writable!("update")
          record.ensure_exact_decimals!
          attrs = record.without_shard_key(record.without_counter_caches(record.writable_attributes))

          # A single-column key is never written; a composite key's columns are, so a save can move the row to new key
          # values (the WHERE names the key the row had)
          {% unless Pk < Tuple %}
            attrs.delete(primary_key_column)
          {% end %}

          cql_update_writing_parents(record.persistence_model.binding, record._cql_key!, attrs) do
            record.persistence_model.update_row!(record._cql_key!, &.set(attrs))
          end

          record
        end

        # Update records matching where attributes with update attributes
        # - **@param** where_attrs [Hash(Symbol, DB::Any)] The attributes to match
        # - **@param** update_attrs [Hash(Symbol, DB::Any)] The attributes to update
        #
        # **Example** Updating records by email
        #
        # ```
        # User.update_by({:email => "alice@example.com"} of Symbol => DB::Any, {:active => true} of Symbol => DB::Any)
        # ```
        def self.update_by(
          where_attrs : Hash(Symbol, DB::Any),
          update_attrs : Hash(Symbol, DB::Any)
        )

          # Remove the ID from the attributes
          {% unless Pk < Tuple %}
            update_attrs.delete(primary_key_column)
          {% end %}

          cql_sti_scoped(CQL::Update.new(self.schema).table(self.table))
            .set(update_attrs)
            .where(where_attrs)
            .commit
        end

        # Sets *attrs* on every row the model's query selects (a soft-deletable model skips deleted rows), with no
        # validations or callbacks, and returns how many changed: `User.update_all(active: true)`. Chain it on a
        # relation to narrow the rows: `User.where { age > 65 }.update_all(retired: true)`.
        def self.update_all(**attrs) : Int64
          query.update_all(**attrs)
        end

        # Adds each amount to its counter column on the rows with *id* (one key or an array), atomically in the
        # database, with no validations, callbacks or timestamps; returns how many rows changed:
        # `Post.update_counters(post.id!, comments_count: 1)`. A negative amount subtracts.
        def self.update_counters(id : Pk | Array(Pk), **counters : Int) : Int64
          query.where_primary_key(id).update_counters(**counters)
        end

        # Adds *by* (default 1) to *column* on the rows with *id*: `Post.increment_counter(:views, post.id!)`.
        def self.increment_counter(column : Symbol, id : Pk | Array(Pk), by amount : Int = 1) : Int64
          query.where_primary_key(id).update_counters({column => amount.to_i64})
        end

        # Subtracts *by* (default 1) from *column* on the rows with *id*.
        def self.decrement_counter(column : Symbol, id : Pk | Array(Pk), by amount : Int = 1) : Int64
          increment_counter(column, id, by: -amount)
        end

        # The earlier form: one UPDATE over the whole table, deleted rows included; returns the driver's result.
        #
        # ```
        # User.update_all({:active => true} of Symbol => DB::Any)
        # ```
        def self.update_all(attrs : Hash(Symbol, DB::Any))
          cql_sti_scoped(CQL::Update.new(self.schema).table(self.table))
            .set(attrs)
            .commit
        end

        # Write this record's columns to its row, without validations or callbacks
        # - **@return** [self] The record
        #
        # **Example** Updating a record
        #
        # ```
        # user.update!
        # ```
        def update!
          check_writable!("update")
          cql_on_record_shard do
            saving_changes do
              {% if Pk < Tuple %}
                persistence_schema.on_rollback(&persistence_snapshot) # a rolled-back move leaves the row where it was
              {% end %}
              updated = persistence_model.update!(self)
              cql_assign_stored(updated.attributes)
              {% if Pk < Tuple %}
                _cql_loaded! # the row has the key's current values now
              {% end %}
            end
          end
          self
        end

        # Assign the given fields and write the record to its row
        # - **@param** attrs [NamedTuple] The fields to update
        # - **@return** [self] The record
        #
        # **Example** Updating a record
        #
        # ```
        # user.update!(name: "Alice", email: "alice@example.com")
        # ```
        def update!(**attrs)
          check_writable!("update")
          self.attributes(**attrs)
          update!
        end

        # Assign the given attributes and write the record to its row
        # - **@param** attrs [Hash(Symbol, DB::Any)] The attributes to update
        # - **@return** [self] The record
        #
        # **Example** Updating a record
        #
        # ```
        # user.update!({:active => true} of Symbol => DB::Any)
        # ```
        def update!(attrs : Hash(Symbol, DB::Any))
          check_writable!("update")
          self.attributes(attrs)
          update!
        end
      end
    end
  end
end
