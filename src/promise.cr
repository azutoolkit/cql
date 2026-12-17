require "./context"
require "./exceptions"

module CQL
  # A value being computed on another fiber: a query started with `load_async`, `count_async`, `pluck_async` and the
  # other `*_async` methods, or any block given to `CQL.async`. `await` waits for it and returns it, or raises what
  # the work raised. Several fibers may await one promise.
  #
  # The fiber carries its caller's `CQL.connected_to` / `CQL.while_preventing_writes` context and telemetry context,
  # and borrows its own connection, so promises run at once as far as the pool allows and wait for a connection
  # beyond that (`checkout_timeout`). A query started inside a transaction runs inline instead: on another connection
  # it would not see the transaction's uncommitted rows.
  #
  # ```
  # total = User.where(active: true).count_async
  # names = User.order(:name).pluck_async(:name, as: String)
  # render(total.await, names.await)
  # ```
  class Promise(T)
    # The work's result: its value, or what it raised.
    private record Settled(T), value : T?, error : Exception?

    @settled : Settled(T)? = nil
    # Set after `@settled`; `@done` closes after both, so a waiter that returns from it reads the settled result.
    @finished = Atomic(Bool).new(false)
    @done = Channel(Nil).new

    # Starts the block on a new fiber with the caller's context.
    def self.run(&block : -> T) : Promise(T)
      promise = new
      context = Context.snapshot
      telemetry_context = Fiber.current.cql_telemetry_context
      spawn(name: "cql.promise") do
        Fiber.current.cql_telemetry_context = telemetry_context
        if context
          Context.within(context) { promise.settle(&block) }
        else
          promise.settle(&block)
        end
      end
      promise
    end

    # Runs the block now, on this fiber, and returns a settled promise: for work that must stay on the caller's
    # connection (an open transaction).
    def self.inline(&block : -> T) : Promise(T)
      new.tap(&.settle(&block))
    end

    protected def initialize
    end

    # Waits for the work and returns its value, or raises what it raised.
    def await : T
      @done.receive? # returns at once once closed; its lock orders the read of the result after the write
      result
    end

    # As `await`, raising `CQL::PromiseTimeout` when the work has not finished after *limit* (it keeps running).
    def await(limit : Time::Span) : T
      select
      when @done.receive?
      when timeout(limit)
        raise PromiseTimeout.new(limit) unless done?
      end
      result
    end

    # Whether the work has finished, with a value or an error.
    def done? : Bool
      @finished.get
    end

    protected def settle(&block : -> T) : Nil
      @settled = begin
        Settled(T).new(block.call, nil)
      rescue ex
        Settled(T).new(nil, ex)
      end
      @finished.set(true)
      @done.close
    end

    private def result : T
      settled = @settled.not_nil!
      if error = settled.error
        raise error
      end
      settled.value.as(T)
    end
  end

  # Starts the block on another fiber and returns its `CQL::Promise`; see there for the context it carries. With
  # *inline* it runs now, on this fiber.
  def self.async(*, inline : Bool = false, &block : -> T) : Promise(T) forall T
    inline ? Promise(T).inline(&block) : Promise(T).run(&block)
  end

  # Starts every item at once and returns their values in order: a `CQL::Promise` is awaited, a relation
  # (`User.where(...)`, not the model class) is loaded (`load_async`) and returned as its records.
  #
  # ```
  # users, total = CQL.parallel(User.order(:name).limit(20), User.count_async)
  # ```
  def self.parallel(*items : *T) forall T
    {% begin %}
      started = { {% for i in 0...T.size %} started(items[{{i}}]), {% end %} }
      { {% for i in 0...T.size %} finished(started[{{i}}]), {% end %} }
    {% end %}
  end

  private def self.started(promise : Promise)
    promise
  end

  private def self.started(relation : ActiveRecord::Queryable::QueryBuilder)
    relation.load_async
  end

  private def self.finished(promise : Promise)
    promise.await
  end

  private def self.finished(relation : ActiveRecord::Queryable::QueryBuilder)
    relation.to_a
  end
end
