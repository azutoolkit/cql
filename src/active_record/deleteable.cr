module CQL
  module ActiveRecord
    module Deleteable
      macro included
        # Internal property to track destroyed state
        @[DB::Field(ignore: true)]
        property destroyed : Bool = false

        # Delete a record by ID
        # - **@param** id [Pk] The ID of the record
        #
        # **Example** Deleting a record by ID
        #
        # ```
        # User.delete!(1)
        # ```
        def self.delete!(id : Pk)
          delete_of(id).commit
        end

        # A delete of the row whose primary key (`primary_key_column`) is *id*.
        protected def self.delete_of(id : Pk) : CQL::Delete
          cql_sti_scoped(CQL::Delete.new(schema).from(table)).where(primary_key_conditions(id))
        end

        # A delete of the rows whose primary key is any of *ids*, already bound (`IdChunks.each`
        # yields them as `DB::Any`, UUIDs as text).
        protected def self.delete_of(ids : Array(DB::Any)) : CQL::Delete
          key = primary_key_expression
          cql_sti_scoped(CQL::Delete.new(schema).from(table)).where { key.in(ids) }
        end

        # Delete records matching specific fields
        # - **@param** fields [NamedTuple] The fields to match
        #
        # **Example** Deleting records by email
        #
        # ```
        # User.delete_by!(email: "alice@example.com")
        # ```
        def self.delete_by!(**fields)
          CQL::ActiveRecord::ColumnCheck.keys!({{@type.id}}, fields, CQL::ActiveRecord::ColumnCheck::Unjoined)
          cql_sti_scoped(CQL::Delete.new(schema).from(table))
            .where(**cql_normalized(fields))
            .commit
        end

        # Delete records matching specific fields
        # - **@param** fields [Hash(Symbol, DB::Any)] The fields to match
        #
        # **Example** Deleting records by email
        #
        # ```
        # User.delete_by!({:email => "alice@example.com"} of Symbol => DB::Any)
        # ```
        def self.delete_by!(fields : Hash(Symbol, DB::Any))
          cql_sti_scoped(CQL::Delete.new(schema).from(table))
            .where(fields)
            .commit
        end

        # Delete all records in the table
        #
        # **Example** Deleting all records
        #
        # ```
        # User.delete_all
        # ```
        def self.delete_all
          cql_sti_scoped(CQL::Delete.new(schema).from(table))
            .commit
        end

        # Deletes the rows with *ids* without callbacks, one statement per chunk of the dialect's
        # bind limit, and returns the number deleted.
        def self.delete_ids(ids : Array) : Int64
          {% if Pk < Tuple %}
            CQL::ActiveRecord::BoundModel(self).new(schema.binding).delete_ids(ids)
          {% else %}
            sum_over_id_chunks(ids) { |chunk| delete_chunk(chunk) }
          {% end %}
        end

        # Runs the block for each chunk of *ids* that fits one statement beside one other bound
        # value, and sums the rows it reports.
        protected def self.sum_over_id_chunks(ids : Array, & : Array(DB::Any) -> Int64) : Int64
          total = 0_i64
          CQL::ActiveRecord::IdChunks.each(ids, adapter.dialect.max_bind_params - 1) { |chunk| total += yield chunk }
          total
        end

        # The type ids are stored as (UUIDs as strings), for reading them back.
        def self.stored_id_type
          {% if Pk == UUID %}UUID | String{% else %}Pk{% end %}
        end

        # The statement `delete_ids` sends for one chunk of ids (soft deletes update instead).
        protected def self.delete_chunk(ids : Array(DB::Any)) : Int64
          delete_of(ids).commit.rows_affected
        end

        # Check if the record has been destroyed (deleted from the database)
        # - **@return** [Bool] True if the record has been destroyed, false otherwise
        #
        # **Example** Checking if the record is destroyed
        # ```
        # user.destroyed?
        # ```
        def destroyed?
          destroyed
        end

        # Delete the record from the database, applying the `dependent:` strategy of its associations
        # - **@return** [Bool] True if deleted successfully, false otherwise
        # - **@raise** [CQL::ActiveRecord::Relations::BaseRelation::RelationError] If a
        #   `restrict_with_error` association has records; nothing is deleted then
        # - **@raise** [CQL::OptimisticLockError] With `optimistic_locking`, if the row no longer has this
        #   copy's version or is gone; nothing is deleted then
        #
        # **Example** Deleting a record
        #
        # ```
        # user.delete!
        # ```
        def delete!
          check_writable!("delete")
          return false if _cql_key.nil?

          cql_on_record_shard do
            check_delete_restrictions

            # Run before destroy callbacks
            return false unless run_callbacks(:before_destroy)

            destroy_in_transaction do
              success = false
              ran = cql_run_around_destroy do
                watch_rollback(:destroy)
                success = delete_with_dependents { delete_row! }
              end
              if success && ran
                run_callbacks(:after_destroy)
                undo_delete_on_rollback
                clear_id!
                self.destroyed = true
              end
              success && ran
            end
          end
        end

        # Runs a delete (the block: whether it removed the row) and its `after_destroy` in one transaction, a
        # savepoint inside an open one, so a callback that raises puts the row back; queues the `after_commit`
        # callbacks after it (the block queues the `after_rollback` ones before its write). A `DB::Rollback` from a callback makes it answer false.
        private def destroy_in_transaction(& : -> Bool) : Bool
          deleted = false
          destroyed_id = _cql_key
          persistence_schema.atomically do
            deleted = yield
            watch_commit(:destroy, destroyed_id) if deleted
          end
          deleted
        end

        # A rollback puts the row back, so the record gets its id back, and `save!` updates it.
        private def undo_delete_on_rollback : Nil
          restore, destroyed = persistence_snapshot, self.destroyed
          persistence_schema.on_rollback { restore.call; self.destroyed = destroyed }
        end

        # Deletes this record's row and reports whether there was one; `optimistic_locking`
        # overrides it to delete only the version this copy read.
        private def delete_row! : Bool
          persistence_model.delete!(_cql_key!).rows_affected > 0
        end
      end
    end
  end
end
