require "../spec_helper"

# Roles: a primary and a replica as two SQLite files, each holding a row that names it, so a read shows which one
# answered.

private def routed_files(name : Symbol) : {String, String}
  primary, replica = spec_sqlite_uri("#{name}_primary.db"), spec_sqlite_uri("#{name}_replica.db")
  {primary, replica}.each_with_index do |uri, index|
    DB.open(uri) do |db|
      db.exec("DROP TABLE IF EXISTS notes")
      db.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)")
      db.exec("INSERT INTO notes (body) VALUES (?)", index.zero? ? "primary" : "replica")
    end
  end
  {primary, replica}
end

private def routed_schema(name : Symbol, automatic : Bool = false, sticky_for : Time::Span = 2.seconds) : CQL::Schema
  primary, replica = routed_files(name)
  source = CQL::RoutedSource.new(
    writing: CQL::DatabaseSource.new(DB.open(primary)),
    reading: CQL::DatabaseSource.new(DB.open(replica)),
    automatic: automatic, sticky_for: sticky_for)
  schema = CQL::Schema.new(name, primary, CQL::Adapter::SQLite, source: source)
  schema.table :notes do
    primary :id, Int64
    text :body
  end
  schema
end

private def answered_by(schema : CQL::Schema) : Array(String)
  schema.query.from(:notes).select(:body).order(:id).all(String)
end

private def roles_of(&) : Array(Symbol?)
  events = [] of CQL::Telemetry::QueryEvent
  CQL::Telemetry.subscribe("routed_source_spec") { |event| events << event }
  begin
    yield
  ensure
    CQL::Telemetry.unsubscribe("routed_source_spec")
  end
  events.map(&.role)
end

class ClosingCountSource < CQL::DatabaseSource
  getter closed = 0

  def close : Nil
    @closed += 1
    super
  end
end

class RoutedNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: RoutedDB, table: :notes

  property body : String = ""

  def initialize(@body : String = "")
  end
end

RoutedDB       = routed_schema(:routed_models)
RoutedStickyDB = routed_schema(:routed_sticky_models, automatic: true, sticky_for: 1.hour)

class RoutedStickyNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: RoutedStickyDB, table: :notes

  property body : String = ""
end

describe CQL::RoutedSource do
  it "runs statements on the writing role, and on another inside connected_to" do
    schema = routed_schema(:routed_explicit)
    answered_by(schema).should eq(["primary"])
    CQL.connected_to(role: :reading) { answered_by(schema) }.should eq(["replica"])
    CQL.connected_to(role: :reading) { CQL.connected_to(role: :writing) { answered_by(schema) } }.should eq(["primary"])
    roles_of { CQL.connected_to(role: :reading) { answered_by(schema) } }.should eq([:reading] of Symbol?)
    roles_of { answered_by(schema) }.should eq([:writing] of Symbol?)
  end

  it "refuses writes in a reading role, unless prevent_writes is false" do
    schema = routed_schema(:routed_writes)
    error = expect_raises(CQL::ReadOnlyError, "writes are prevented while connected to role :reading") do
      CQL.connected_to(role: :reading) { schema.insert.into(:notes).values(body: "nope").commit }
    end
    error.operation.should eq(:insert)
    error.role.should eq(:reading)
    CQL.connected_to(role: :reading, prevent_writes: false) { schema.insert.into(:notes).values(body: "late").commit }
    CQL.connected_to(role: :reading) { answered_by(schema) }.should eq(["replica", "late"])
    answered_by(schema).should eq(["primary"])
  end

  it "names the roles it has when asked for another" do
    schema = routed_schema(:routed_unknown)
    expect_raises(ArgumentError, "No connection source for role :analytics; this source's roles: writing, reading") do
      CQL.connected_to(role: :analytics) { answered_by(schema) }
    end
  end

  it "keeps a transaction on the role it began in" do
    schema = routed_schema(:routed_transactions, automatic: true)
    schema.transaction { answered_by(schema) }.should eq(["primary"])
    CQL.connected_to(role: :reading) do
      schema.transaction { CQL.connected_to(role: :writing) { answered_by(schema) } }
    end.should eq(["replica"])
    roles_of { schema.transaction { answered_by(schema) } }.should eq([:writing] of Symbol?)
  end

  it "sends reads to the reading role automatically, and a fiber's reads after its write to the writing role" do
    schema = routed_schema(:routed_automatic, automatic: true, sticky_for: 1.hour)
    answered_by(schema).should eq(["replica"])
    schema.insert.into(:notes).values(body: "written").commit
    answered_by(schema).should eq(["primary", "written"])

    other = Channel(Array(String)).new
    spawn { other.send(answered_by(schema)) }
    other.receive.should eq(["replica"])
    CQL.connected_to(role: :reading) { answered_by(schema) }.should eq(["replica"])
  end

  it "reads from the reading role right after a write when sticky_for is zero" do
    schema = routed_schema(:routed_not_sticky, automatic: true, sticky_for: Time::Span.zero)
    schema.insert.into(:notes).values(body: "written").commit
    answered_by(schema).should eq(["replica"])
  end

  it "keeps a locking read and every write on the writing role" do
    schema = routed_schema(:routed_locks, automatic: true, sticky_for: Time::Span.zero)
    source = schema.source.as(CQL::RoutedSource)
    source.role_for(:select, "SELECT * FROM notes WHERE id = 1 FOR UPDATE").should eq(:writing)
    source.role_for(:select, "SELECT * FROM notes FOR KEY SHARE").should eq(:writing)
    source.role_for(:select, "SELECT * FROM notes LOCK IN SHARE MODE").should eq(:writing)
    source.role_for(:select, "SELECT * FROM notes").should eq(:reading)
    source.role_for(:explain, "EXPLAIN SELECT 1").should eq(:reading)
    {:insert, :update, :delete, :ddl}.each { |kind| source.role_for(kind, "").should eq(:writing) }
  end

  it "routes a model as it routes the schema" do
    RoutedNote.first.try(&.body).should eq("primary")
    CQL.connected_to(role: :reading) { RoutedNote.first.try(&.body) }.should eq("replica")
    expect_raises(CQL::ReadOnlyError) { CQL.connected_to(role: :reading) { RoutedNote.new("x").save! } }
  end

  it "refuses an incomplete or mixed set of sources" do
    sqlite = CQL::DatabaseSource.new(DB.open("sqlite3::memory:"))
    expect_raises(ArgumentError, "needs a source for its writing role :writing") do
      CQL::RoutedSource.new({:reading => sqlite.as(CQL::ConnectionSource)})
    end
    expect_raises(ArgumentError, "automatic: true needs a source for its reading role :reading") do
      CQL::RoutedSource.new(writing: sqlite, automatic: true)
    end
    expect_raises(ArgumentError, "sticky_for must not be negative") do
      CQL::RoutedSource.new(writing: sqlite, sticky_for: -1.second)
    end
  end

  it "reports each role's pool and closes a source shared by two roles once" do
    shared = ClosingCountSource.new(DB.open("sqlite3::memory:"))
    other = ClosingCountSource.new(DB.open("sqlite3::memory:"))
    source = CQL::RoutedSource.new({:writing => shared.as(CQL::ConnectionSource), :reading => shared.as(CQL::ConnectionSource),
                                    :analytics => other.as(CQL::ConnectionSource)})
    source.pool_stats(:reading).should eq(source.pool_stats)
    source.close
    {shared.closed, other.closed}.should eq({1, 1})
    expect_raises(ArgumentError) { source.pool_stats(:reports) }
  end

  it "forgets a transaction's role when it raises, and runs a savepoint on the same role" do
    schema = routed_schema(:routed_raising, automatic: true)
    CQL.connected_to(role: :writing) do
      expect_raises(Exception, "boom") { schema.transaction { raise "boom" } }
    end
    CQL.connected_to(role: :reading) do
      schema.transaction do
        schema.transaction { answered_by(schema) }.should eq(["replica"])
      end
    end
    roles_of { answered_by(schema) }.should eq([:reading] of Symbol?)
  end

  it "keeps an outer transaction's role when a nested pin of the same fiber ends" do
    source = routed_schema(:routed_nested_pin, automatic: true).source.as(CQL::RoutedSource)
    CQL.connected_to(role: :reading) do
      outer = source.pin_transaction.not_nil!
      inner = source.pin_transaction.not_nil!
      {outer.owner, inner.owner, inner.role}.should eq({true, false, :reading})
      source.unpin_transaction(inner)
      CQL.connected_to(role: :writing) { source.role_for(:select, "SELECT 1") }.should eq(:reading)
      source.unpin_transaction(outer)
      CQL.connected_to(role: :writing) { source.role_for(:select, "SELECT 1") }.should eq(:writing)
    end
  end

  it "refuses to lend a connection or a transaction itself" do
    source = routed_schema(:routed_direct).source
    expect_raises(CQL::Error, "pick(role).using_connection") { source.using_connection { } }
    expect_raises(CQL::Error, "pick(role).transaction") { source.transaction { } }
  end

  it "passes a fiber's read-your-writes window on to the promises it starts" do
    done = Channel(Array(String)).new
    spawn { done.send(RoutedStickyNote.order(:id).pluck_async(:body, as: String).await) }
    done.receive.should eq(["replica"])
    spawn do
      RoutedStickyDB.insert.into(:notes).values(body: "written").commit
      done.send(RoutedStickyNote.order(:id).pluck_async(:body, as: String).await)
    end
    done.receive.should eq(["primary", "written"])
    spawn do
      RoutedStickyDB.insert.into(:notes).values(body: "again").commit
      done.send(CQL.connected_to(role: :reading) { RoutedStickyNote.order(:id).pluck_async(:body, as: String).await })
    end
    done.receive.should eq(["replica"]) # an explicit role wins over the window
  end

  it "lends with_connection from the fiber's role" do
    schema = routed_schema(:routed_with_connection)
    CQL.connected_to(role: :reading) do
      schema.with_connection(&.query_one("SELECT body FROM notes", as: String))
    end.should eq("replica")
    schema.with_connection(&.query_one("SELECT body FROM notes", as: String)).should eq("primary")
  end

  it "keeps a write's stickiness until its transaction ends" do
    schema = routed_schema(:routed_sticky_transaction, automatic: true, sticky_for: 300.milliseconds)
    schema.transaction do
      schema.insert.into(:notes).values(body: "later").commit
      sleep 400.milliseconds
    end
    roles_of { answered_by(schema) }.should eq([:writing] of Symbol?)
  end

  it "keeps a write in an open transaction when another fiber's write prunes the others" do
    schema = routed_schema(:routed_sticky_prune, automatic: true, sticky_for: 300.milliseconds)
    source = schema.source.as(CQL::RoutedSource)
    schema.transaction do
      schema.insert.into(:notes).values(body: "later").commit
      sleep 1100.milliseconds # the first write set the prune time to now + sticky_for clamped to 1 s..1 min
      done = Channel(Nil).new
      spawn { source.role_for(:insert, "INSERT"); done.send(nil) } # another fiber's write runs the prune
      done.receive
    end
    roles_of { answered_by(schema) }.should eq([:writing] of Symbol?)
  end
end

describe "CQL.connected_to and CQL.while_preventing_writes" do
  it "nest, the innermost block deciding" do
    CQL.current_role.should be_nil
    CQL.preventing_writes?.should be_false
    CQL.connected_to(role: :reading) do
      CQL.current_role.should eq(:reading)
      CQL.connected_to?(:reading).should be_true
      CQL.connected_to?(:writing).should be_false
      CQL.preventing_writes?.should be_true
      CQL.while_preventing_writes(false) { CQL.preventing_writes?.should be_false }
      CQL.connected_to(role: :writing) { CQL.preventing_writes?.should be_false }
      CQL.connected_to(role: :writing, prevent_writes: true) { CQL.preventing_writes?.should be_true }
      CQL.connected_to(role: :writing, prevent_writes: false) { CQL.preventing_writes?.should be_false }
    end
    CQL.while_preventing_writes do
      CQL.current_role.should be_nil
      CQL.connected_to(role: :analytics, prevent_writes: false) { CQL.preventing_writes?.should be_false }
    end
    expect_raises(Exception, "boom") { CQL.connected_to(role: :reading) { raise "boom" } }
    CQL.current_role.should be_nil
    CQL.preventing_writes?.should be_false
  end

  it "start empty in a spawned fiber" do
    seen = Channel({Symbol?, Bool}).new
    CQL.connected_to(role: :reading) do
      spawn { seen.send({CQL.current_role, CQL.preventing_writes?}) }
      seen.receive.should eq({nil, false})
    end
  end

  it "refuse writes on a schema without roles and let its reads run, reporting the schema's name" do
    schema = spec_sqlite_schema("prevent_writes.db")
    schema.exec("DROP TABLE IF EXISTS items")
    schema.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)")
    schema.table :items do
      primary :id, Int64
      text :name
    end
    schema.insert.into(:items).values(name: "kept").commit

    CQL.while_preventing_writes do
      expect_raises(CQL::ReadOnlyError, "inside CQL.while_preventing_writes") { schema.insert.into(:items).values(name: "x").commit }
      expect_raises(CQL::ReadOnlyError) { schema.update.table(:items).set(name: "x").commit }
      expect_raises(CQL::ReadOnlyError) { schema.delete.from(:items).commit }
      expect_raises(CQL::ReadOnlyError) { schema.exec("DROP TABLE items") }
      expect_raises(CQL::ReadOnlyError) { schema.exec("SELECT name FROM items FOR UPDATE") }
      schema.query.from(:items).select(:name).all(String).should eq(["kept"])
    end
    CQL.connected_to(role: :reading) { schema.query.from(:items).select(:name).all(String) }.should eq(["kept"])

    events = [] of CQL::Telemetry::QueryEvent
    CQL::Telemetry.subscribe("prevent_writes_spec") { |event| events << event }
    begin
      schema.query.from(:items).select(:name).all(String)
    ensure
      CQL::Telemetry.unsubscribe("prevent_writes_spec")
    end
    events.map { |event| {event.database, event.role} }.should eq([{:spec_sqlite, nil}])
  end
end
