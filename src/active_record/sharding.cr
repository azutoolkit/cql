module CQL
  module ActiveRecord
    # Records of a table sharded with `shard_by` (`CQL::Sharding`): a model that says `shard_by :tenant_id` keeps
    # the key value each record was read or saved with, and runs that record's save, update, reload and delete on
    # its shard. A model without it runs its writes where its statements' keys send them, and a statement by id alone
    # needs `CQL.connected_to(shard: ...)`.
    #
    # ```
    # AppDB.table :orders do
    #   primary :id, Int64
    #   bigint :tenant_id
    #   shard_by :tenant_id, CQL::Sharding::Hash.new(%i[s0 s1 s2])
    # end
    #
    # class Order
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context schema: AppDB, table: :orders
    #   shard_by :tenant_id
    #
    #   property tenant_id : Int64 = 0
    # end
    #
    # order = Order.where(tenant_id: 7).first! # routed by the key
    # order.total = 10
    # order.save # UPDATE ... on tenant 7's shard
    # ```
    module Sharding
      macro included
        # :nodoc:
        # The shard this record's writes and reload run on; nil for a model without `shard_by`.
        def record_shard : Symbol?
        end

        # :nodoc:
        # The shard of a row with *attrs* (`create!(attrs)`); nil for a model without `shard_by`.
        def self.cql_shard_for(attrs : Hash(Symbol, DB::Any)) : Symbol?
        end

        # :nodoc:
        # *attrs* without the shard key, which an update never writes; raises when the record's key changed.
        def without_shard_key(attrs : Hash(Symbol, DB::Any)) : Hash(Symbol, DB::Any)
          attrs
        end

        # :nodoc:
        # Takes the record's key value as the one its row has (after a read or an insert).
        def _cql_store_shard_key! : Nil
        end

        # :nodoc:
        # Runs the block on *shard* when there is one: a shard frame for the statements and the transaction it opens.
        def self.cql_on_shard(shard : Symbol?, &)
          CQL::Context.within(shard.try { |name| CQL::Context::Frame.new(nil, nil, name) }) { yield }
        end

        # :nodoc:
        def cql_on_record_shard(&)
          self.class.cql_on_shard(record_shard) { yield }
        end
      end

      # Declares the table's shard key *column* on the model (the strategy is the table's, `Table#shard_by`), so each
      # record runs its writes on its own shard.
      #
      # The key value is kept when a record is read or inserted: a save after the key changed raises `ArgumentError`
      # (CQL does not move rows between shards). `record_shard` names the record's shard, for reading its associations
      # with `CQL.connected_to(shard: record.record_shard)`.
      macro shard_by(column)
        @[DB::Field(ignore: true)]
        @[JSON::Field(ignore: true)]
        @[YAML::Field(ignore: true)]
        @_cql_stored_shard_key : DB::Any = nil

        def self.new(rs : ::DB::ResultSet)
          record = previous_def
          record._cql_store_shard_key!
          record
        end

        # The shard of this record's row: the shard of the key value it was read or inserted with, else (a new record)
        # of its current key value.
        def record_shard : Symbol?
          source = persistence_schema.source
          return unless source.is_a?(CQL::ShardedSource)
          key = self.class.cql_declared_shard_key(persistence_schema)
          stored = cql_row_shard_key
          key.strategy.shard_for(stored.nil? ? cql_shard_key_value : stored)
        end

        # :nodoc:
        def self.cql_shard_for(attrs : Hash(Symbol, DB::Any)) : Symbol?
          return unless schema.source.is_a?(CQL::ShardedSource)
          cql_declared_shard_key(schema).strategy.shard_for(attrs[{{column}}]?)
        end

        # :nodoc:
        def self.cql_declared_shard_key(schema : CQL::Schema) : CQL::Sharding::Key
          key = schema.shard_key(table) || raise ArgumentError.new("#{name} says shard_by :{{column.id}}, but :#{table} " \
                                                                   "declares no shard key (Table#shard_by)")
          return key if key.column == {{column}}
          raise ArgumentError.new("#{name} says shard_by :{{column.id}}, but :#{table} is sharded by :#{key.column}")
        end

        # :nodoc:
        def without_shard_key(attrs : Hash(Symbol, DB::Any)) : Hash(Symbol, DB::Any)
          stored = cql_row_shard_key
          unless stored.nil? || stored == cql_shard_key_value
            raise ArgumentError.new("#{self.class.name}: refused a save that changes {{column.id}}, the shard key: CQL " \
                                    "does not move rows between shards (insert a copy there, then delete this one)")
          end
          attrs.reject { |name, _| name == {{column}} }
        end

        # :nodoc:
        def _cql_store_shard_key! : Nil
          @_cql_stored_shard_key = cql_shard_key_value
        end

        # The key as the row stores it (`attributes`: a UUID as text, an enum as its stored value), so a record and
        # `create!(attrs)` hand the strategy the same value.
        private def cql_shard_key_value : DB::Any
          attributes[{{column}}]?
        end

        # The key the record's row has; nil once it has no row (deleted, or its insert rolled back).
        private def cql_row_shard_key : DB::Any
          @_cql_stored_shard_key unless new_record?
        end
      end
    end
  end
end
