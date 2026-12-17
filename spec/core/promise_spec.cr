require "../spec_helper"

AsyncDB = spec_sqlite_schema("promises.db").tap do |schema|
  schema.exec("DROP TABLE IF EXISTS async_notes")
  schema.exec("CREATE TABLE async_notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, stars INTEGER NOT NULL)")
  schema.table :async_notes do
    primary :id, Int64
    text :body
    integer :stars
  end
  schema.table :async_missing do
    primary :id, Int64
  end
end

class AsyncNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AsyncDB, table: :async_notes

  property body : String = ""
  property stars : Int32 = 0

  def initialize(@body : String = "", @stars : Int32 = 0)
  end
end

class AsyncMissing
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AsyncDB, table: :async_missing
end

private def fibers_of_statements(&) : Array(Fiber)
  fibers = [] of Fiber
  CQL::Telemetry.subscribe("promise_spec") { fibers << Fiber.current }
  begin
    yield
  ensure
    CQL::Telemetry.unsubscribe("promise_spec")
  end
  fibers
end

private def reset_notes : Nil
  AsyncDB.exec("DELETE FROM async_notes")
  AsyncNote.create!(body: "ada", stars: 3)
  AsyncNote.create!(body: "grace", stars: 5)
end

describe CQL::Promise do
  it "returns the block's value from another fiber" do
    caller = Fiber.current
    promise = CQL.async { {Fiber.current.same?(caller), 42} }
    promise.await.should eq({false, 42})
    promise.done?.should be_true
  end

  it "raises what the work raised, on every await" do
    failing = CQL.async do
      raise ArgumentError.new("no") if Fiber.current
      1
    end
    2.times { expect_raises(ArgumentError, "no") { failing.await } }
  end

  it "lets several fibers await one promise" do
    gate = Channel(Nil).new
    promise = CQL.async { gate.receive; :ready }
    results = Channel(Symbol).new
    3.times { spawn { results.send(promise.await) } }
    gate.send(nil)
    Array.new(3) { results.receive }.should eq([:ready, :ready, :ready])
  end

  it "raises PromiseTimeout when the work is slow, and returns it once done" do
    gate = Channel(Nil).new
    promise = CQL.async { gate.receive; 7 }
    error = expect_raises(CQL::PromiseTimeout) { promise.await(10.milliseconds) }
    error.timeout.should eq(10.milliseconds)
    gate.send(nil)
    promise.await(1.second).should eq(7)
  end

  it "carries the caller's role, write prevention and telemetry context" do
    CQL::Telemetry.with_context("job-7") do
      CQL.connected_to(role: :reading) do
        CQL.async { {CQL.current_role, CQL.preventing_writes?, CQL::Telemetry.current_context} }.await
      end
    end.should eq({:reading, true, "job-7"})
    CQL.async { {CQL.current_role, CQL.preventing_writes?, CQL::Telemetry.current_context} }.await.should eq({nil, false, nil})
  end

  it "runs inline when asked" do
    caller = Fiber.current
    CQL.async(inline: true) { Fiber.current.same?(caller) }.await.should be_true
  end
end

describe "async relation reads" do
  it "read on another fiber what the synchronous forms read" do
    reset_notes
    relation = AsyncNote.order(:id)
    relation.load_async.should be(relation)
    relation.map(&.body).should eq(%w[ada grace])
    relation.count_async.await.should eq(2)
    relation.sum_async(:stars).await.should eq(8)
    relation.minimum_async(:stars).await.should eq(3)
    relation.maximum_async(:stars).await.should eq(5)
    relation.average_async(:stars).await.should eq(4.0)
    relation.pluck_async(:body, as: String).await.should eq(%w[ada grace])
    relation.pluck_async { body }.await.should eq(%w[ada grace])
    relation.ids_async.await.size.should eq(2)
    relation.exists_async.await.should be_true
    AsyncNote.where(body: "nobody").exists_async.await.should be_false
  end

  it "run their statements on another fiber" do
    reset_notes
    caller = Fiber.current
    fibers = fibers_of_statements do
      AsyncNote.count_async.await
      AsyncNote.order(:id).load_async.to_a
    end
    fibers.size.should eq(2)
    fibers.none?(&.same?(caller)).should be_true
  end

  it "run inline on a model bound to one connection, which two fibers cannot share" do
    reset_notes
    caller = Fiber.current
    DB.open(spec_sqlite_uri("promises.db")) do |db|
      db.using_connection do |connection|
        fibers = fibers_of_statements { AsyncNote.on(connection).count_async.await.should eq(2) }
        fibers.size.should eq(1)
        fibers.all?(&.same?(caller)).should be_true
      end
    end
  end

  it "refuse a write in a promise started inside a reading role" do
    promise = CQL.connected_to(role: :reading) { CQL.async { AsyncNote.create!(body: "x", stars: 1) } }
    expect_raises(CQL::ReadOnlyError) { promise.await }
  end

  it "keep reading after reload while a load is pending" do
    reset_notes
    relation = AsyncNote.order(:id).load_async
    relation.reload.map(&.body).should eq(%w[ada grace])
  end

  it "are offered on the model class" do
    reset_notes
    AsyncNote.count_async.await.should eq(2)
    AsyncNote.pluck_async { stars }.await.sort.should eq([3, 5])
    AsyncNote.pluck_async(:body, as: String).await.sort.should eq(%w[ada grace])
    AsyncNote.load_async.to_a.size.should eq(2)
  end

  it "load a selected relation's rows" do
    reset_notes
    AsyncNote.order(:id).select(:body).load_async.map(&.body).should eq(%w[ada grace])
  end

  it "raise a failed load at every read, without reading again" do
    relation = AsyncMissing.where(id: 1).load_async
    fibers = fibers_of_statements do
      2.times { expect_raises(Exception, /no such table/) { relation.to_a } }
    end
    fibers.size.should eq(1) # the background read; the second to_a raises its error again
  end

  it "run inline inside a transaction, so they see its rows" do
    reset_notes
    AsyncDB.transaction do
      AsyncNote.create!(body: "katherine", stars: 4)
      AsyncNote.count_async.await.should eq(3)
      AsyncNote.order(:id).load_async.map(&.body).should eq(%w[ada grace katherine])
      raise DB::Rollback.new
    end
    AsyncNote.count.should eq(2)
  end
end

describe "CQL.parallel" do
  it "starts every item and returns their values in order" do
    reset_notes
    names, total = CQL.parallel(AsyncNote.order(:id), AsyncNote.count_async)
    names.map(&.body).should eq(%w[ada grace])
    total.should eq(2)

    a, b, c = CQL.parallel(AsyncNote.count_async, AsyncNote.where(body: "ada"), CQL.async { :done })
    {a, b.map(&.body), c}.should eq({2, ["ada"], :done})
  end
end
