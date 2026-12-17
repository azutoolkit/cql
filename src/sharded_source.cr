require "./connection_source"
require "./context"
require "./routed_source"

module CQL
  # A connection source with one source per shard. A schema built on it sends each statement to one shard: the one
  # a sharded table's key picks (`Table#shard_by`, read from the statement's WHERE or its inserted rows), else the
  # fiber's `CQL.connected_to(shard:)`, else *default*. A statement that has none of these raises
  # `CQL::ShardNotSelectedError`.
  #
  # A shard's source may be a `RoutedSource`, so each shard keeps its own primary and replicas: `connected_to(role:)`
  # and automatic switching work inside the shard. A transaction runs on the shard it began on; a statement for
  # another shard inside it raises `CQL::CrossShardError`.
  #
  # ```
  # source = CQL::ShardedSource.new({
  #   :eu => CQL::DatabaseSource.new(DB.open(ENV["EU_DATABASE_URL"])),
  #   :us => CQL::DatabaseSource.new(DB.open(ENV["US_DATABASE_URL"])),
  # }, default: :eu)
  # AppDB = CQL::Schema.define(:app_db, ENV["EU_DATABASE_URL"], CQL::Adapter::Postgres, source: source) { }
  # ```
  class ShardedSource < ConnectionSource
    getter default : Symbol?

    @transaction_shards = {} of Fiber => {Symbol, TransactionPin?}
    @in_transaction = Atomic(Int32).new(0)
    @mutex = CQL::Compat::Mutex.new

    def initialize(shards : Hash(Symbol, ConnectionSource), *, @default : Symbol? = nil)
      raise ArgumentError.new("A ShardedSource needs at least one shard") if shards.empty?
      @shards = shards.dup # a later change to the caller's hash does not reroute
      raise ArgumentError.new("A ShardedSource cannot serve a shard of another") if @shards.each_value.any?(ShardedSource)
      if (name = @default) && !@shards.has_key?(name)
        raise ArgumentError.new("ShardedSource has no shard :#{name} to be its default; its shards: #{shard_names}")
      end
      adapters = @shards.values.compact_map(&.adapter).uniq!
      raise ArgumentError.new("ShardedSource shards speak different adapters: #{adapters.join(", ")}") if adapters.size > 1
    end

    # The shard names, in the order given.
    def shards : Array(Symbol)
      @shards.keys
    end

    # The source of *shard*; an unknown shard raises `ArgumentError` naming the shards there are.
    def source(shard : Symbol) : ConnectionSource
      @shards[shard]? || raise ArgumentError.new("No connection source for shard :#{shard}; this source's shards: #{shard_names}")
    end

    # :nodoc:
    # The shard a statement that its keys do not place goes to: the fiber's `connected_to(shard:)`, or the default.
    def current_shard : Symbol
      Context.shard.try { |shard| source(shard); return shard }
      @default || raise ShardNotSelectedError.new(shards)
    end

    # :nodoc:
    # The shard the fiber's statements run on, its transaction's first; nil when there is none.
    def current_shard? : Symbol?
      transaction_shard(Fiber.current) || Context.shard || @default
    end

    # :nodoc:
    def role_for(operation : Symbol, sql : String) : Symbol?
      shard = current_shard
      if pinned = transaction_shard(Fiber.current)
        raise CrossShardError.new(pinned, shard) if pinned != shard
      end
      source(shard).role_for(operation, sql)
    end

    # :nodoc:
    def sticky_role : Symbol?
      current_shard?.try { |shard| source(shard).sticky_role }
    end

    # Whether a shard's source lends one connection to every borrower: work for another fiber then runs inline.
    def lends_one_connection? : Bool
      @shards.each_value.any?(&.lends_one_connection?)
    end

    def begins_transactions? : Bool
      current_shard?.try { |shard| source(shard).begins_transactions? } || @shards.each_value.all?(&.begins_transactions?)
    end

    # :nodoc:
    def pick(role : Symbol?) : ConnectionSource
      shard = transaction_shard(Fiber.current) || current_shard
      source(shard).pick(role)
    end

    # A sharded source lends no connection itself: a schema asks `pick` for the shard's source and borrows from that.
    def using_connection(& : DB::Connection -> _)
      raise CQL::Error.new("ShardedSource lends connections through the source of a shard: use pick(role).using_connection")
    end

    # As `using_connection`: a schema opens its transactions on `pick(role)`.
    def transaction(& : DB::Transaction -> _)
      raise CQL::Error.new("ShardedSource opens transactions on the source of a shard: use pick(role).transaction")
    end

    # :ditto:
    def transaction(before_begin : String, & : DB::Transaction -> _)
      transaction { }
    end

    # :nodoc:
    def pin_transaction : TransactionPin?
      fiber = Fiber.current
      return TransactionPin.new(nil, Time.instant, owner: false) if transaction_shard(fiber)
      shard = Context.shard.try { |name| source(name); name } || @default || raise ShardNotSelectedError.new(shards, transaction: true)
      inner = source(shard).pin_transaction
      @mutex.synchronize { @transaction_shards[fiber] = {shard, inner} }
      @in_transaction.add(1)
      TransactionPin.new(inner.try(&.role), Time.instant, owner: true)
    end

    # :nodoc:
    def unpin_transaction(pin : TransactionPin) : Nil
      return unless pin.owner
      fiber = Fiber.current
      entry = @mutex.synchronize { @transaction_shards.delete(fiber) }
      @in_transaction.sub(1)
      if entry
        shard, inner = entry
        inner.try { |inner_pin| source(shard).unpin_transaction(inner_pin) }
      end
    end

    def validate! : Nil
      @shards.each_value(&.validate!)
    end

    # The pool of the shard a statement would run on now (`current_shard?`: a transaction's, the fiber's, the
    # default), else the first shard's; `pool_stats(shard)` for another.
    def pool_stats : PoolStats
      pool_stats(current_shard? || shards.first)
    end

    def pool_stats(shard : Symbol) : PoolStats
      source(shard).pool_stats
    end

    # Closes every shard's source once, also one that serves two shards.
    def close : Nil
      @shards.values.uniq!(&.object_id).each(&.close)
    end

    def database_uri(uri : String) : String
      source(@default || shards.first).database_uri(uri)
    end

    def adapter : Adapter?
      @shards.values.compact_map(&.adapter).first?
    end

    private def transaction_shard(fiber : Fiber) : Symbol?
      return if @in_transaction.get.zero?
      @mutex.synchronize { @transaction_shards[fiber]?.try(&.[0]) }
    end

    private def shard_names : String
      @shards.keys.map { |shard| ":#{shard}" }.join(", ")
    end
  end
end
