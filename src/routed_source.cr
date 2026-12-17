require "./connection_source"
require "./context"
require "./operation_kind"

module CQL
  # A connection source with one source per role: a primary (`:writing`) and a replica (`:reading`), say. A schema
  # built on it sends each statement to the role of the running fiber (`CQL.connected_to`), and to the writing role
  # otherwise. With *automatic*, a read outside any `connected_to` block goes to the reading role, unless the fiber
  # wrote in the last *sticky_for* (so it reads its own writes) or takes row locks (`SELECT ... FOR UPDATE`).
  #
  # A transaction runs on the role it began in, every statement in it included. Each role's source keeps its own
  # pool. Write prevention is `CQL.connected_to`'s: a source does not know which of its databases refuse writes.
  #
  # ```
  # source = CQL::RoutedSource.new(
  #   writing: CQL::DatabaseSource.new(DB.open(ENV["DATABASE_URL"])),
  #   reading: CQL::DatabaseSource.new(DB.open(ENV["REPLICA_URL"])),
  #   automatic: true)
  # AppDB = CQL::Schema.define(:app_db, ENV["DATABASE_URL"], CQL::Adapter::Postgres, source: source) { }
  # ```
  class RoutedSource < ConnectionSource
    getter writing_role : Symbol
    getter reading_role : Symbol
    getter? automatic : Bool
    getter sticky_for : Time::Span

    # The role each fiber's open transaction began in.
    @transaction_roles = {} of Fiber => Symbol
    # When each fiber last wrote, for *automatic* reads; entries older than *sticky_for* are dropped as it grows.
    @last_writes = {} of Fiber => Time::Instant
    @prune_at = Time.instant
    # How many fibers hold a transaction role, so a statement outside any transaction takes no lock.
    @in_transaction = Atomic(Int32).new(0)
    @mutex = CQL::Compat::Mutex.new

    # A primary and, optionally, a replica.
    def self.new(*, writing : ConnectionSource, reading : ConnectionSource? = nil, automatic : Bool = false, sticky_for : Time::Span = 2.seconds)
      roles = {:writing => writing.as(ConnectionSource)}
      roles[:reading] = reading if reading
      new(roles, automatic: automatic, sticky_for: sticky_for)
    end

    # Sources by role; *writing_role* is where writes and transactions go by default, *reading_role* where
    # *automatic* sends reads. All of them must speak one adapter.
    def initialize(roles : Hash(Symbol, ConnectionSource), *, @writing_role : Symbol = :writing, @reading_role : Symbol = :reading,
                   @automatic : Bool = false, @sticky_for : Time::Span = 2.seconds)
      @roles = roles.dup # a later change to the caller's hash does not reroute
      raise ArgumentError.new("A RoutedSource cannot serve a role of another") if @roles.each_value.any?(RoutedSource)
      raise ArgumentError.new("A RoutedSource cannot serve a ShardedSource: give each shard its own RoutedSource") if @roles.each_value.any?(ShardedSource)
      raise ArgumentError.new("RoutedSource needs a source for its writing role :#{@writing_role}") unless @roles.has_key?(@writing_role)
      if @automatic && !@roles.has_key?(@reading_role)
        raise ArgumentError.new("RoutedSource with automatic: true needs a source for its reading role :#{@reading_role}")
      end
      raise ArgumentError.new("sticky_for must not be negative, got #{@sticky_for}") if @sticky_for < Time::Span.zero
      adapters = @roles.values.compact_map(&.adapter).uniq!
      raise ArgumentError.new("RoutedSource sources speak different adapters: #{adapters.join(", ")}") if adapters.size > 1
    end

    # A copy of the sources by role.
    def roles : Hash(Symbol, ConnectionSource)
      @roles.dup
    end

    # The source of *role*; an unknown role raises `ArgumentError` naming the roles there are.
    def source(role : Symbol) : ConnectionSource
      @roles[role]? || raise ArgumentError.new("No connection source for role :#{role}; this source's roles: #{@roles.keys.join(", ")}")
    end

    # :nodoc:
    def role_for(operation : Symbol, sql : String) : Symbol?
      reads = operation.in?(:select, :explain) && !OperationKind.locks_rows?(sql)
      remember_write unless reads
      if role = transaction_role(Fiber.current)
        return role
      end
      if role = Context.role
        source(role)
        return role
      end
      @automatic && reads && !sticky? ? @reading_role : @writing_role
    end

    # :nodoc:
    def sticky_role : Symbol?
      @writing_role if @automatic && Context.role.nil? && sticky? # an explicit connected_to role wins, as in role_for
    end

    # :nodoc:
    def pick(role : Symbol?) : ConnectionSource
      source(role || current_role)
    end

    # A routed source lends no connection itself: a schema asks `pick` for the role's source and borrows from that.
    def using_connection(& : DB::Connection -> _)
      raise CQL::Error.new("RoutedSource lends connections through the source of a role: use pick(role).using_connection")
    end

    # As `using_connection`: a schema opens its transactions on `pick(role)`.
    def transaction(& : DB::Transaction -> _)
      raise CQL::Error.new("RoutedSource opens transactions on the source of a role: use pick(role).transaction")
    end

    # :ditto:
    def transaction(before_begin : String, & : DB::Transaction -> _)
      transaction { }
    end

    # :nodoc:
    def pin_transaction : TransactionPin?
      fiber = Fiber.current
      if outer = transaction_role(fiber)
        return TransactionPin.new(outer, Time.instant, owner: false)
      end
      role = current_role
      source(role)
      @mutex.synchronize { @transaction_roles[fiber] = role }
      @in_transaction.add(1)
      TransactionPin.new(role, Time.instant, owner: true)
    end

    # :nodoc:
    def unpin_transaction(pin : TransactionPin) : Nil
      return unless pin.owner
      fiber = Fiber.current
      @mutex.synchronize { @transaction_roles.delete(fiber) }
      @in_transaction.sub(1)
      renew_write(fiber, pin.begun)
    end

    def validate! : Nil
      @roles.each_value(&.validate!)
    end

    def begins_transactions? : Bool
      source(current_role).begins_transactions?
    end

    # The writing role's pool; `pool_stats(role)` for another.
    def pool_stats : PoolStats
      pool_stats(@writing_role)
    end

    def pool_stats(role : Symbol) : PoolStats
      source(role).pool_stats
    end

    # Closes every role's source once, also one that serves two roles.
    def close : Nil
      @roles.values.uniq!(&.object_id).each(&.close)
    end

    def database_uri(uri : String) : String
      source(@writing_role).database_uri(uri)
    end

    def adapter : Adapter?
      @roles.values.compact_map(&.adapter).first?
    end

    # The fiber's `connected_to` role, or the writing role.
    private def current_role : Symbol
      Context.role || @writing_role
    end

    private def transaction_role(fiber : Fiber) : Symbol?
      return if @in_transaction.get.zero?
      @mutex.synchronize { @transaction_roles[fiber]? }
    end

    # Counts from the statement's start; `renew_write` moves it to the end of the transaction it ran in.
    private def remember_write : Nil
      return if !@automatic || @sticky_for.zero?
      now = Time.instant
      @mutex.synchronize do
        prune(now) if now >= @prune_at
        @last_writes[Fiber.current] = now
      end
    end

    # A transaction that wrote keeps its fiber on the primary for *sticky_for* after it ends, not after its first write.
    private def renew_write(fiber : Fiber, begun : Time::Instant) : Nil
      return unless @automatic
      @mutex.synchronize do
        written = @last_writes[fiber]?
        @last_writes[fiber] = Time.instant if written && written >= begun
      end
    end

    # At most once per *sticky_for*, between a second and a minute: drops expired entries and those of dead fibers,
    # never one of a fiber inside a transaction (`renew_write` extends it when the transaction ends).
    private def prune(now : Time::Instant) : Nil
      @last_writes.reject! do |fiber, written|
        fiber.dead? || (now - written >= @sticky_for && !@transaction_roles.has_key?(fiber))
      end
      @prune_at = now + @sticky_for.clamp(1.second, 1.minute)
    end

    private def sticky? : Bool
      return false if @sticky_for.zero?
      at = @mutex.synchronize { @last_writes[Fiber.current]? }
      !!at && Time.instant - at < @sticky_for
    end
  end
end
