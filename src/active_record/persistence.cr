require "./timestamp_manager"

module CQL
  module ActiveRecord
    module Persistence
      macro included
        include CQL::ActiveRecord::TimestampManager
        # Reload the record from the database
        # - **@return** [self] The record, with its stored values
        #
        # **Example** Reloading a record
        #
        # ```
        # user.reload!
        # ```
        def reload!
          record = cql_on_record_shard { CQL::ActiveRecord::DefaultScope.skip { persistence_model.find!(_cql_key!) } }
          cql_assign_stored(record.attributes)
          clear_association_caches
          self
        end

        # Forgets every loaded `has_many`, `many_to_many` and cached `has_one` association (through the
        # `_forget_<name>_association` each one defines), so the next read queries again. `belongs_to`
        # compares its key on each read.
        def clear_association_caches : Nil
          {% verbatim do %}
            {% for type in [@type] + @type.ancestors %}
              {% for method in type.methods %}
                {% if method.name.starts_with?("_forget_") && method.name.ends_with?("_association") %}
                  {{ method.name }}
                {% end %}
              {% end %}
            {% end %}
          {% end %}
        end

        # Check if the record has been persisted to the database
        # - **@return** [Bool] True if the record has an ID, false otherwise
        #
        # **Example** Checking if the record is persisted
        # ```
        # user.persisted?
        # ```
        def persisted?
          !_cql_key.nil?
        end

        # Check if the record is a new record (not yet saved to the database)
        # - **@return** [Bool] True if the record is new (no ID), false if persisted
        #
        # **Example** Checking if the record is new
        # ```
        # user.new_record?
        # ```
        def new_record?
          _cql_key.nil?
        end

        # `valid?` and `errors` check a record as `save` will: one without an id as `:create`, others as `:update`.
        private def default_validation_context : Symbol?
          new_record? ? :create : :update
        end

        # Touch one or more timestamp attributes without triggering callbacks
        # Updates the specified timestamp fields to the current time and saves
        # directly to the database without running validations or callbacks.
        #
        # - **@param** *fields [Symbol] The timestamp fields to update (defaults to :updated_at)
        # - **@param** time [Time] The time to set (defaults to Time.utc)
        # - **@return** [Bool] True if the touch operation was successful
        # - **@raise** [CQL::Error] If the record is new (has no id)
        #
        # **Example** Touch the updated_at timestamp
        #
        # ```
        # user.touch
        # ```
        #
        # **Example** Touch specific timestamp fields
        #
        # ```
        # user.touch(:created_at, :updated_at)
        # ```
        #
        # **Example** Touch with a specific time
        #
        # ```
        # user.touch(:updated_at, time: Time.utc - 1.hour)
        # ```
        def touch(*fields, time : Time = Time.utc)
          check_writable!("touch")
          raise CQL::Error.new("Cannot touch on a new record object") if new_record?

          # Default to :updated_at if no fields specified
          touch_fields = fields.empty? ? [:updated_at] : fields.to_a

          # Build the attributes hash for the update
          attrs = {} of Symbol => DB::Any
          touch_fields.each do |field|
            attrs[field] = time.as(DB::Any)
          end

          # Get the table schema to validate the columns exist
          table = persistence_schema.fetch_table(persistence_model.table, model: self.class.name)
          attrs.each do |field_name, _|
            column = table.columns[field_name]?
            unless column
              raise table.unknown_column(field_name)
            end
            # Note: For now, we skip timestamp validation to focus on core functionality
            # In production, you may want to validate that these are timestamp columns
          end

          # Update the database directly without callbacks
          result = persistence_model.update_of(_cql_key!).set(attrs).commit

          # Update the local instance attributes to match
          if result.rows_affected > 0
            # Update the local attributes using the attributes setter if available
            attrs_for_local_update = {} of Symbol => DB::Any
            touch_fields.each do |field|
              attrs_for_local_update[field] = time.as(DB::Any)
            end
            self.attributes(attrs_for_local_update) if self.responds_to?(:attributes)
            true
          else
            false
          end
        end

        # Touch the updated_at timestamp
        # Convenience method that calls touch with :updated_at
        # - **@param** time [Time] The time to set (defaults to Time.utc)
        # - **@return** [Bool] True if the touch operation was successful
        #
        # **Example** Touch the updated_at timestamp
        #
        # ```
        # user.touch!
        # ```
        def touch!(time : Time = Time.utc)
          touch(:updated_at, time: time)
        end

        # Class method to touch multiple records by IDs without callbacks
        # Updates the specified timestamp fields for multiple records
        # - **@param** ids [Array(Pk)] The IDs of the records to touch
        # - **@param** *fields [Symbol] The timestamp fields to update (defaults to :updated_at)
        # - **@param** time [Time] The time to set (defaults to Time.utc)
        # - **@return** [Int64] Number of records touched
        #
        # **Example** Touch multiple records
        #
        # ```
        # User.touch_all([1_i64, 2_i64, 3_i64])
        # User.touch_all([1_i64, 2_i64, 3_i64], :created_at, :updated_at)
        # ```
        def self.touch_all(ids : Array(Pk), *fields, time : Time = Time.utc)
          return 0_i64 if ids.empty?
          {% if Pk < Tuple %}
            CQL::ActiveRecord::BoundModel(self).new(schema.binding).touch_all(ids, *fields, time: time)
          {% else %}

          # Default to :updated_at if no fields specified
          touch_fields = fields.empty? ? [:updated_at] : fields.to_a

          # Build the attributes hash for the update
          attrs = {} of Symbol => DB::Any
          touch_fields.each do |field|
            attrs[field] = time.as(DB::Any)
          end

          # Get the table schema to validate the columns exist
          table = {{@type.id}}.schema.fetch_table({{@type.id}}.table, model: {{@type.id}}.name)
          attrs.each do |field_name, _|
            column = table.columns[field_name]?
            unless column
              raise table.unknown_column(field_name)
            end
            # Note: For now, we skip timestamp validation to focus on core functionality
            # In production, you may want to validate that these are timestamp columns
          end

          # One UPDATE ... IN per chunk of keys, each statement also binding the touched values. The
          # chunks are separate statements: wrap the call in a transaction to make it all-or-nothing.
          touched = 0_i64
          CQL::ActiveRecord::IdChunks.each(ids, adapter.dialect.max_bind_params - attrs.size) do |chunk|
            touched += update_of(chunk).set(attrs).commit.rows_affected
          end
          touched
          {% end %}
        end

        # Save the record to the database or update it if it already exists
        # - **@return** [Bool] True if saved; false if the record is invalid (see `errors`), a callback halted, or an after callback rolled the write back with `DB::Rollback`
        # - **@raise** [CQL::RecordNotFound] If a saved record's row is gone (deleted, or its insert rolled back)
        #
        # The write and the `after_create`/`after_update`/`after_save` callbacks run in one transaction: a
        # callback that raises rolls the write back (`DB::Rollback` does too, and `save` then returns false).
        # A record bound to a bare `DB::Connection` is the exception: its write runs as is.
        #
        # **Example** Saving a record
        #
        # ```
        # user.save || puts(user.errors.map(&.message).join(", "))
        # ```
        def save : Bool
          save_record(strict: false)
        end

        # Shared body of `save` and `save!` (*strict*: raise `ValidationError` instead of answering false). The
        # errors start empty before `before_validation`, so an `errors.add` in either validation callback or in a
        # validator stops the save as a failed rule does.
        private def save_record(strict : Bool) : Bool
          check_writable!("save")
          cql_normalize_attributes!
          # Set timestamps before running callbacks
          set_timestamps!

          # A record with an id is updated, even a soft-deleted one, whose `persisted?` is false
          context = new_record? ? :create : :update
          fill_secure_tokens! if context == :create
          reset_errors
          return false unless run_callbacks(:before_validation, context)
          return false unless validation_passed?(run_validations(nil, fresh: false), strict)
          return false unless run_callbacks(:after_validation, context)
          return false unless validation_passed?(errors, strict)

          # Read again: a validation callback may have given the record an id.
          return false unless run_callbacks(:before_save, new_record? ? :create : :update)

          creating = new_record?
          return false unless run_callbacks(creating ? :before_create : :before_update)

          saved = false
          begin
            cql_on_record_shard do
              persistence_schema.atomically do
                saved = write_with_after_callbacks(creating)
              end
            end
          rescue ex : CQL::RecordNotUnique
            # Two writers passed a `uniqueness:` rule: the unique index refused the second, which is that rule's error.
            raise ex unless cql_unique_violation_error?(ex)
            raise CQL::ActiveRecord::Validations::ValidationError.new(errors) if strict
            return false
          ensure
            # The insert's rollback hook holds a copy of a struct record: forget the id here too. (A struct
            # keeps its id when COMMIT itself is refused, which only that hook sees.)
            clear_id! if creating && !saved
          end
          saved
        end

        private def validation_passed?(errors : CQL::Errors, strict : Bool) : Bool
          return true if errors.empty?
          raise CQL::ActiveRecord::Validations::ValidationError.new(errors) if strict
          false
        end

        # The write and the callbacks after it, which `save_record` runs in one transaction (a savepoint
        # inside an open one): a callback that raises undoes the write. `around_save` wraps the write and its
        # `after_create` / `after_update`, `around_create` / `around_update` the write alone; one that does not
        # yield stops the save (false), and nothing after it runs.
        private def write_with_after_callbacks(creating : Bool) : Bool
          context = creating ? :create : :update
          wrote = false
          saved = cql_run_around_save(context) do
            if creating
              wrote = cql_run_around_create do
                watch_rollback(context)
                insert_record
              end
              run_callbacks(:after_create) if wrote
            else
              wrote = cql_run_around_update do
                watch_rollback(context)
                update!
              end
              run_callbacks(:after_update) if wrote
            end
          end
          return false unless saved && wrote
          run_callbacks(:after_save, context)
          watch_commit(context)
          true
        end

        # Already validated; the instance create! would validate again. A struct is inserted as a copy: the id
        # comes back from it.
        private def insert_record : Nil
          saving_changes do
            self.id = persistence_model.create!(self)._cql_key!
            _cql_store_shard_key!
          end
        end

        # Runs a write of this record. `DirtyTracking` replaces it to keep what the write changed.
        private def saving_changes(&) : Nil
          yield
        end

        # Automatically set timestamp fields before save
        # Sets created_at on create and updated_at on both create and update
        # Uses TimestampManager module for consistent timestamp handling
        private def set_timestamps!
          timestamp_attrs = prepare_timestamps(new_record?)
          apply_timestamps(timestamp_attrs)
        end

        # Save the record to the database or update it if it already exists
        # Raises an exception if the record cannot be saved
        # - **@return** [Bool] True when saved
        # - **@raise** [CQL::RecordInvalid] If the record is invalid (as `Validations::ValidationError`)
        # - **@raise** [CQL::RecordNotSaved] If a callback halts the save or rolls it back with `DB::Rollback`
        # - **@raise** [CQL::RecordNotFound] If a saved record's row is gone (deleted, or its insert rolled back)
        #
        # **Example** Saving a record with exception handling
        #
        # ```
        # begin
        #   user.save!
        # rescue ex : CQL::RecordInvalid
        #   # Handle validation errors
        #   puts "Validation failed: #{ex.error_messages.join(", ")}"
        # rescue ex : CQL::RecordNotSaved
        #   # Handle other save errors
        #   puts "Save failed: #{ex.message}"
        # end
        # ```
        def save!
          save_record(strict: true) || raise CQL::RecordNotSaved.new("Failed to save the record")
        end
      end
    end
  end
end
