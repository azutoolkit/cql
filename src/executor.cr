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

    protected def executor=(value : Executor?)
      @executor = value
    end
  end

  # The one place a statement is actually executed: it is timed once, and that
  # measurement feeds telemetry (events, tracing) and the performance monitor.
  module Execution
    def self.run(executor : Executor, sql : String, params : Array(DB::Any), operation : Symbol, track : Bool = true, &)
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
        report(executor, role, operation, sql, params, started, connected, ex, nil, monitor)
        raise translated(executor, ex)
      end
      report(executor, role, operation, sql, params, started, connected, nil, result, monitor)
      result
    end

    # A driver's constraint violation as a `CQL::ConstraintError`, so every engine raises the same names; any other
    # error unchanged. Telemetry has already recorded the driver's error.
    private def self.translated(executor : Executor, error : Exception) : Exception
      executor.adapter.dialect.constraint_error(error) || error
    end

    # A statement whose connection never arrived waited for it until it failed.
    private def self.report(executor, role, operation, sql, params, started, connected, error, result, monitor) : Nil
      finished = Time.instant
      event = Telemetry.query_event(executor.adapter, operation, sql, params, finished - started, error, result,
        (connected || finished) - started, role: role, database: executor.database_name)
      Telemetry.publish(event)
      monitor.try &.record(event, params)
    end
  end
end
