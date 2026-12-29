module CQL
  module ActiveRecord
    # The SoftDeletable module provides "paranoid" delete functionality,
    # allowing records to be marked as deleted with a timestamp rather than
    # being physically removed from the database.
    #
    # ## Features
    #
    # - Mark records as deleted using `deleted_at` timestamp
    # - Automatic filtering of soft-deleted records from queries
    # - `with_deleted`, `only_deleted` class methods for accessing soft-deleted records
    # - `restore` functionality to undelete records
    # - Integration with existing Active Record patterns
    #
    # ## Usage
    #
    # The table needs a nullable `deleted_at` column:
    #
    # ```
    # AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
    #   table :accounts do
    #     primary :id, Int64, auto_increment: true
    #     column :name, String
    #     column :deleted_at, Time, null: true
    #   end
    # end
    #
    # class Account
    #   include CQL::ActiveRecord::Model(Int64)
    #   include CQL::ActiveRecord::SoftDeletable # adds property deleted_at : Time?
    #   db_context AppDB, :accounts
    #
    #   property name : String = ""
    #
    #   def initialize
    #   end
    # end
    #
    # # Basic usage
    # account = Account.create!(name: "John")
    # account.delete! # Soft deletes the account (sets deleted_at)
    # Account.all     # Returns accounts without soft-deleted ones
    #
    # # Working with soft-deleted records
    # Account.with_deleted.all # Returns all accounts including soft-deleted
    # Account.only_deleted.all # Returns only soft-deleted accounts
    # account.restore!         # Restores a soft-deleted account
    # account.force_delete!    # Permanently deletes the account
    # ```
    module SoftDeletable
      macro included
        # Add deleted_at timestamp tracking
        property deleted_at : Time? = nil

        # Mark the model as soft deletable
        @@_acts_as_paranoid = true

        # Define class method to check if model uses soft deletes
        def self.acts_as_paranoid?
          @@_acts_as_paranoid
        end

        # Override the base query method to automatically exclude soft-deleted records
        @[CQL::ActiveRecord::StaticQuery]
        def self.query
          if acts_as_paranoid?
            previous_def.where { {{@type.id}}.table_column(:deleted_at).null}
          else
            previous_def
          end
        end

        # Every record, soft-deleted ones included. It starts a query, since a relation from `query`
        # already filters the soft-deleted rows out (only `unscope(:where)` and friends drop that filter).
        def self.with_deleted
          query_without_soft_delete_filter
        end

        # Only the soft-deleted records; like `with_deleted`, it starts a query.
        def self.only_deleted
          query_without_soft_delete_filter.where { {{@type.id}}.table_column(:deleted_at).not_null }
        end

        # The model's query without the soft-delete filter, its `default_scope` kept.
        def self.query_without_soft_delete_filter
          default_scoped(QueryBuilder(self).from_model(self))
        end

        # Check if this record is soft deleted
        def deleted? : Bool
          !@deleted_at.nil?
        end

        # Check if this record is not soft deleted
        def persisted? : Bool
          !new_record? && !deleted?
        end

        # Override delete! to perform soft delete; the `dependent:` strategies of the associations
        # still apply, and `restore!` does not undo them. An already soft deleted record is left as it
        # is (false, no callbacks), so it keeps its first `deleted_at`. So is one whose row another process deleted
        # since it was loaded: false, and the counts and `after_destroy` callbacks run for the first delete only.
        def delete! : Bool
          check_writable!("delete")
          return false if _cql_key.nil? || deleted?

          check_delete_restrictions

          # Run before destroy callbacks
          return false unless run_callbacks(:before_destroy)

          timestamp = Time.utc

          destroy_in_transaction do
            success = false
            ran = cql_run_around_destroy do
              watch_rollback(:destroy)
              success = delete_with_dependents { write_deleted_at(timestamp) }
            end
            if success && ran
              undo_soft_delete_on_rollback
              @deleted_at = timestamp
              run_callbacks(:after_destroy)
              self.destroyed = true
            end
            success && ran
          end
        end

        # Permanently delete the record from the database, applying the `dependent:` strategies
        def force_delete! : Bool
          check_writable!("delete")
          return false if _cql_key.nil?

          check_delete_restrictions

          # Run before destroy callbacks
          return false unless run_callbacks(:before_destroy)

          destroy_in_transaction do
            success = false
            ran = cql_run_around_destroy do
              watch_rollback(:destroy)
              success = delete_with_dependents { persistence_model.force_delete!(_cql_key!).rows_affected > 0 }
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

        # Stamps this record's row deleted at *value*, or restores it for nil; whether the row changed. One that already
        # is as asked does not: another copy of the record got there first.
        private def write_deleted_at(value : Time?) : Bool
          column = ::Expression::Column.new(self.class.cql_column(:deleted_at))
          pending = value ? column.null : column.not_null
          persistence_model.update_of(_cql_key!).set({:deleted_at => value.as(DB::Any)})
            .where { pending }
            .commit.rows_affected > 0
        end

        # A rollback undoes a soft delete or a restore, so the record's `deleted_at` is what its row holds again.
        private def undo_soft_delete_on_rollback : Nil
          deleted_at, destroyed = @deleted_at, self.destroyed
          persistence_schema.on_rollback { @deleted_at = deleted_at; self.destroyed = destroyed }
        end

        # Restore a soft-deleted record; false when its row is gone or already restored
        def restore! : Bool
          check_writable!("restore")
          return false unless deleted?

          # The record changes only once the row did: a failed or empty UPDATE leaves it deleted. Its counter caches
          # count it again and its touched parents are touched, in the same transaction.
          restored = false
          if self.class.cql_writes_parents?
            persistence_schema.atomically do
              restored = write_deleted_at(nil)
              _cql_write_parents(1_i64) if restored
            end
          else
            restored = write_deleted_at(nil)
          end
          return false unless restored

          undo_soft_delete_on_rollback
          @deleted_at = nil
          self.destroyed = false
          true
        end

        # Class method to restore a record by ID
        def self.restore!(id : Pk) : Bool
          record = unscoped.find(id)
          return false unless record && record.deleted?
          record.restore!
        end

        # Delete a record by ID (soft delete)
        def self.delete!(id : Pk)
          record = unscoped.find(id)
          return false unless record

          success = record.delete!
          success
        end

        # Force delete a record by ID (permanent delete)
        def self.force_delete!(id : Pk)
          delete_of(id).commit
        end

        # Soft delete records matching specific fields, record by record in one transaction
        def self.delete_by!(**fields)
          rows_affected = 0_i64

          schema.transaction do
            unscoped.where(**fields).all.each do |record|
              rows_affected += 1 if record.delete!
            end
          end

          DB::ExecResult.new(rows_affected: rows_affected, last_insert_id: 0_i64)
        end

        # Force delete records matching specific fields
        def self.force_delete_by!(**fields)
          CQL::ActiveRecord::ColumnCheck.keys!(self, fields, CQL::ActiveRecord::ColumnCheck::Unjoined)
          cql_sti_scoped(CQL::Delete.new(schema).from(table))
            .where(**cql_normalized(fields))
            .commit
        end

        # Soft deletes a chunk of ids for `delete_ids`: sets `deleted_at` instead of deleting.
        protected def self.delete_chunk(ids : Array(DB::Any)) : Int64
          set_deleted_at(ids, Time.utc)
        end

        # Soft deleting only stamps rows not already deleted, so their first `deleted_at` stands and
        # the count is of rows this call deleted.
        private def self.set_deleted_at(ids : Array(DB::Any), value : Time?) : Int64
          keys = primary_key_expression.in(ids)
          deleted_at = ::Expression::Column.new(cql_column(:deleted_at))
          rows = value ? keys & deleted_at.null : keys
          cql_sti_scoped(CQL::Update.new(schema).table(table)).set({:deleted_at => value.as(DB::Any)})
            .where { rows }
            .commit.rows_affected
        end

        # Soft deletes every active record and returns how many, in bulk unless the model
        # declares destroy callbacks.
        def self.delete_all : Int64
          query.delete_all
        end

        # Force delete all records in the table
        def self.force_delete_all
          cql_sti_scoped(CQL::Delete.new(schema).from(table))
            .commit
        end

        # Restores every soft-deleted record with one UPDATE per chunk of ids and returns how many.
        def self.restore_all : Int64
          {% if Pk < Tuple %}
            CQL::ActiveRecord::BoundModel(self).new(schema.binding).restore_all
          {% else %}
            sum_over_id_chunks(only_deleted.ids(as: stored_id_type)) { |chunk| set_deleted_at(chunk, nil) }
          {% end %}
        end

        # Count including soft-deleted records
        def self.count_with_deleted(column : Symbol = :*)
          with_deleted.count(column)
        end

        # Count only soft-deleted records
        def self.count_only_deleted(column : Symbol = :*)
          only_deleted.count(column)
        end
    end
    end
  end
end
