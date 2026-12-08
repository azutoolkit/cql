module CQL
  module ActiveRecord
    module Transactional
      macro included
        # Defines a class method `transaction` on the model.
        # This method will use the model's schema to execute a database transaction.
        #
        # Example (with transaction object):
        # ```
        # User.transaction do |tx|
        #   # Operations within this block are part of the transaction
        #   user = User.create!(name: "John Doe", email: "john@example.com")
        #   user.update!(email: "john.doe@example.com")
        #   # If any exception is raised here, the transaction will be rolled back.
        #   # tx.rollback # to manually rollback
        # end
        # ```
        def self.transaction(&block : DB::Transaction -> _)
          self.schema.transaction do |tx|
            yield tx
          end
        end

        # *isolation* and *read_only* set the transaction's modes, as `CQL::Schema#transaction` does:
        # `User.transaction(isolation: :serializable, read_only: true) { }`. Overloads of their own, so a model's
        # `def self.transaction(&)` keeps overriding the call without options.
        def self.transaction(*, isolation : CQL::IsolationLevel?, read_only : Bool = false, &block : DB::Transaction -> _)
          self.schema.transaction(isolation: isolation, read_only: read_only) do |tx|
            yield tx
          end
        end

        # :ditto:
        def self.transaction(*, read_only : Bool, &block : DB::Transaction -> _)
          self.schema.transaction(read_only: read_only) do |tx|
            yield tx
          end
        end

        # Defines a class method `transaction` that takes an existing transaction
        # to create a nested transaction (SAVEPOINT).
        #
        # This method allows for operations to be grouped within a savepoint
        # of an outer transaction. If the block raises an exception or if
        # `tx.rollback` is called on the yielded transaction object, only
        # the operations within this nested block (since the savepoint)
        # will be rolled back. The outer transaction will remain active.
        #
        # Example (nested transaction):
        # ```
        # User.transaction do |outer_tx|
        #   # Operations in outer transaction
        #   User.create!(name: "Outer User", email: "outer@example.com")
        #
        #   User.transaction(outer_tx) do |inner_tx|
        #     # Operations in nested transaction (savepoint)
        #     User.create!(name: "Inner User", email: "inner@example.com")
        #     # If an error occurs here, or if inner_tx.rollback is called,
        #     # only the creation of "Inner User" is rolled back.
        #     # The "Outer User" would still be part of the outer_tx,
        #     # pending commit or rollback of outer_tx.
        #     # inner_tx.rollback # to manually rollback the nested part
        #   end
        #
        #   # Outer transaction continues...
        # end
        # ```
        def self.transaction(existing_tx : DB::Transaction, &block : DB::Transaction -> _)
          # With *existing_tx* as the fiber's transaction, the schema opens the savepoint itself: the
          # savepoint then has rollback hooks of its own, which run when only it rolls back.
          self.schema.transaction(existing_tx) do
            self.schema.transaction { |savepoint| yield savepoint }
          end
        end
      end
    end
  end
end
