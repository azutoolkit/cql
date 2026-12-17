require "./telemetry"
require "./context"

module CQL
  # Where statements run: a `Schema` (a pooled connection, or the current
  # fiber's transaction) or one pinned connection.
  module Executor
    abstract def adapter : Adapter
    abstract def exec_query(& : DB::Connection -> _)

    # :nodoc:
    # The role a statement of kind *operation* runs on (`CQL::RoutedSource`), or nil when the executor has no roles.
    def route(operation : Symbol, sql : String) : Symbol?
    end

    # :nodoc:
    # As `exec_query`, on *role*'s connection when the executor has roles.
    def exec_query(role : Symbol?, & : DB::Connection -> _)
      exec_query { |connection| yield connection }
    end

    # :nodoc:
    # The name telemetry reports the statements under (a schema's name), or nil.
    def database_name : Symbol?
    end

    # :nodoc:
    # The shard telemetry reports the statements under (`CQL::ShardedSource`), or nil.
    def shard_name : Symbol?
    end
  end

  # Runs everything on one specific connection, e.g. inside a transaction that
  # was started on it.
  class ConnectionExecutor
    include Executor

    getter adapter : Adapter

    def initialize(@adapter : Adapter, @connection : DB::Connection)
    end

    def exec_query(& : DB::Connection -> _)
      yield @connection
    end
  end

  # Lets a statement run on an explicit connection or executor:
  # `query.using(connection)`, `query.using(engine)`.
  module Pinnable
    @executor : Executor? = nil

    abstract def schema : Schema

    def using(connection : DB::Connection) : self
      using(ConnectionExecutor.new(schema.adapter, connection))
    end

    def using(executor : Executor) : self
      @executor = executor
      self
    end

    def executor : Executor
      if reader = schema.binding.try(&.read_executor)
        if self.is_a?(CQL::Insert) || self.is_a?(CQL::Update) || self.is_a?(CQL::Delete)
          raise CQL::Error.new("Executor-only bindings do not support writes")
        end
        return @executor || reader
      end
      @executor || schema
    end

    # :nodoc:
    # The shard this statement's keys pick on a sharded schema (`CQL::Sharding`), nil when it has none or the
    # executor was chosen with `using`: it then runs on the fiber's shard or the source's default.
    def shard_target : Symbol?
      return if @executor
      source = schema.source
      return unless source.is_a?(ShardedSource)
      shard_scope.try { |scope| Sharding.shard_for(schema, source, scope) }
    end

    # :nodoc:
    # What the statement touches, for a sharded schema to pick its shard (`CQL::Sharding`); nil leaves it to the
    # fiber's shard.
    def shard_scope : Sharding::Scope?
    end

    # :nodoc:
    # The executor chosen with `using`, nil when the statement routes itself.
    def pinned_executor : Executor?
      @executor
    end

    # :nodoc:
    # Runs where *other* runs: on its `using` executor, else routed like any statement. `using(other.executor)`
    # would pin the schema and turn shard routing off.
    def pinned_like(other : Pinnable) : self
      @executor = other.pinned_executor
      self
    end

    protected def executor=(value : Executor?)
      @executor = value
    end
  end

  # The one place a statement is actually executed: it is timed once, and that
  # measurement feeds telemetry (events, tracing) and the performance monitor.
  module Execution
    #
    # *shard*: the shard the statement's keys picked (`Pinnable#shard_target`); it runs inside that shard's frame.
    def self.run(executor : Executor, sql : String, params : Array(DB::Any), operation : Symbol, track : Bool = true,
                 shard : Symbol? = nil, &)
      frame = Context::Frame.new(nil, nil, shard) if shard && Context.shard != shard
      Context.within(frame) { run_routed(executor, sql, params, operation, track, shard) { |connection| yield connection } }
    end

    private def self.run_routed(executor : Executor, sql : String, params : Array(DB::Any), operation : Symbol, track : Bool,
                                shard : Symbol?, &)
      writes = !operation.in?(:select, :explain)
      if writes && executor.is_a?(Schema) && executor.source.is_a?(ReadOnlyExecutorSource)
        raise CQL::Error.new("Executor-only bindings do not support writes; bind a database, connection or transaction")
      end
      raise ReadOnlyError.new(operation, Context.role) if Context.preventing_writes? && (writes || OperationKind.locks_rows?(sql))
      role = executor.route(operation, sql)
      monitor = CQL::Performance.monitor if track
      monitor = nil unless monitor.try &.enabled?
      unless Telemetry.observing? || monitor
        begin
          return Telemetry.in_span(operation, sql) { executor.exec_query(role) { |connection| yield connection } }
        rescue ex
          raise translated(executor, ex)
        end
      end

      started = Time.instant
      connected = nil
      begin
        result = Telemetry.in_span(operation, sql) do
          executor.exec_query(role) do |connection|
            connected = Time.instant
            yield connection
          end
        end
      rescue ex
        report(executor, role, operation, sql, params, started, connected, ex, nil, monitor, shard)
        raise translated(executor, ex)
      end
      report(executor, role, operation, sql, params, started, connected, nil, result, monitor, shard)
      result
    end

    # A driver's constraint violation as a `CQL::ConstraintError`, so every engine raises the same names; any other
    # error unchanged. Telemetry has already recorded the driver's error.
    private def self.translated(executor : Executor, error : Exception) : Exception
      executor.adapter.dialect.constraint_error(error) || error
    end

    # A statement whose connection never arrived waited for it until it failed.
    private def self.report(executor, role, operation, sql, params, started, connected, error, result, monitor, shard) : Nil
      finished = Time.instant
      event = Telemetry.query_event(executor.adapter, operation, sql, params, finished - started, error, result,
        (connected || finished) - started, role: role, database: executor.database_name, shard: shard || executor.shard_name)
      Telemetry.publish(event)
      monitor.try &.record(event, params)
    end
  end
end
