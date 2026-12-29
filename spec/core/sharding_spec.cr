require "../spec_helper"

# Shards: three SQLite files. Each holds a `notes` row naming its shard (an unsharded table, so a read shows which
# shard answered) and an `orders` table sharded by `tenant_id` with the tenant's shard chosen as `tenant_id % 3`.

TENANT_SHARD = CQL::Sharding::Lookup.new(%i[s0 s1 s2]) { |key| %i[s0 s1 s2][key.as(Int).to_i64 % 3] }

private def shard_files(name : Symbol) : Hash(Symbol, String)
  uris = {} of Symbol => String
  %i[s0 s1 s2].each do |shard|
    uri = spec_sqlite_uri("#{name}_#{shard}.db")
    DB.open(uri) do |db|
      db.exec("DROP TABLE IF EXISTS notes")
      db.exec("DROP TABLE IF EXISTS orders")
      db.exec("DROP TABLE IF EXISTS lines")
      db.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)")
      db.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, body TEXT NOT NULL, lock_version INTEGER NOT NULL DEFAULT 1)")
      db.exec("CREATE TABLE lines (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, order_id INTEGER NOT NULL)")
      db.exec("INSERT INTO notes (body) VALUES (?)", shard.to_s)
    end
    uris[shard] = uri
  end
  uris
end

private def sharded_schema(name : Symbol, default : Symbol? = :s0, sources : Hash(Symbol, CQL::ConnectionSource)? = nil) : CQL::Schema
  uris = shard_files(name)
  sources ||= uris.transform_values { |uri| CQL::DatabaseSource.new(DB.open(uri)).as(CQL::ConnectionSource) }
  schema = CQL::Schema.new(name, uris[:s0], CQL::Adapter::SQLite, source: CQL::ShardedSource.new(sources, default: default))
  schema.table :notes do
    primary :id, Int64
    text :body
  end
  schema.table :orders do
    primary :id, Int64
    bigint :tenant_id
    text :body
    integer :lock_version, default: 1
    shard_by :tenant_id, TENANT_SHARD
  end
  schema.table :lines do
    primary :id, Int64
    bigint :tenant_id
    bigint :order_id
  end
  schema.shard_by :lines, :tenant_id, TENANT_SHARD
  schema
end

private def answered_by(schema : CQL::Schema) : Array(String)
  schema.query.from(:notes).select(:body).all(String)
end

# The body of every order on *shard*, read straight from its file.
private def orders_on(name : Symbol, shard : Symbol) : Array(String)
  DB.open(spec_sqlite_uri("#{name}_#{shard}.db")) { |db| db.query_all("SELECT body FROM orders ORDER BY id", as: String) }
end

private def shards_of(&) : Array(Symbol?)
  events = [] of CQL::Telemetry::QueryEvent
  CQL::Telemetry.subscribe("sharding_spec") { |event| events << event }
  begin
    yield
  ensure
    CQL::Telemetry.unsubscribe("sharding_spec")
  end
  events.map(&.shard)
end

ShardModelsDB = sharded_schema(:shard_models)

class ShardOrder
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ShardModelsDB, table: :orders
  shard_by :tenant_id

  property tenant_id : Int64 = 0
  property body : String = ""

  def initialize(@tenant_id : Int64 = 0, @body : String = "")
  end
end

# Changes only what changed, so its UPDATE leaves the key out by itself.
class ShardTrackedOrder
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: ShardModelsDB, table: :orders
  shard_by :tenant_id

  property tenant_id : Int64 = 0
  property body : String = ""
end

# A struct record is a copy: it must keep its stored key through each copy.
struct ShardOrderValue
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ShardModelsDB, table: :orders
  shard_by :tenant_id

  property tenant_id : Int64 = 0
  property body : String = ""

  def initialize(@tenant_id : Int64 = 0, @body : String = "")
  end
end

class ShardLockedOrder
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::OptimisticLocking
  db_context schema: ShardModelsDB, table: :orders
  shard_by :tenant_id
  optimistic_locking

  property tenant_id : Int64 = 0
  property body : String = ""
  property lock_version : Int32 = 1
end

# Names a column the table is not sharded by.
class ShardMisdeclaredOrder
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ShardModelsDB, table: :orders
  shard_by :body

  property tenant_id : Int64 = 0
  property body : String = ""

  def initialize(@tenant_id : Int64 = 0, @body : String = "")
  end
end

class ShardLine
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ShardModelsDB, table: :lines
  shard_by :tenant_id

  property tenant_id : Int64 = 0
  property order_id : Int64?

  def initialize(@tenant_id : Int64 = 0, @order_id : Int64? = nil)
  end
end

class ShardOrderWithLine
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ShardModelsDB, table: :orders
  shard_by :tenant_id

  property tenant_id : Int64 = 0
  property body : String = ""
  has_one :line, ShardLine, foreign_key: :order_id

  def initialize(@tenant_id : Int64 = 0, @body : String = "")
  end
end

describe CQL::Sharding::Hash do
  it "spreads keys the same way in every process, whatever integer type carries them" do
    strategy = CQL::Sharding::Hash.new(%i[s0 s1 s2])
    (1..6).map { |key| strategy.shard_for(key) }.should eq(%i[s2 s1 s0 s2 s1 s1])
    strategy.shard_for(7_i64).should eq(strategy.shard_for(7))
    strategy.shard_for("acme").should eq(:s2)
  end

  it "spreads sequential keys evenly" do
    strategy = CQL::Sharding::Hash.new(%i[a b c d])
    counts = (1..4000).map { |key| strategy.shard_for(key) }.tally
    counts.values.each(&.should(be_close(1000, 100)))
  end

  it "refuses no shards, a shard listed twice and a nil key" do
    expect_raises(ArgumentError) { CQL::Sharding::Hash.new([] of Symbol) }
    expect_raises(ArgumentError, /twice/) { CQL::Sharding::Hash.new(%i[a a]) }
    expect_raises(ArgumentError, /nil/) { CQL::Sharding::Hash.new(%i[a]).shard_for(nil) }
  end
end

describe CQL::Sharding::Range do
  it "places keys by range and tells which shards a range of keys meets" do
    strategy = CQL::Sharding::Range.new({(0_i64...100_i64) => :old, (100_i64...200_i64) => :mid, (200_i64..) => :new})
    strategy.shards.should eq(%i[old mid new])
    strategy.shard_for(99).should eq(:old)
    strategy.shard_for(100).should eq(:mid)
    strategy.shard_for(5000).should eq(:new)
    strategy.shards_between(50, 99).should eq(%i[old])
    strategy.shards_between(99, 100).should eq(%i[old mid])
    strategy.shards_between(150, 10_000).should eq(%i[mid new])
    expect_raises(ArgumentError, /No shard range holds the key -1/) { strategy.shard_for(-1) }
    expect_raises(ArgumentError, /integer keys/) { strategy.shard_for("x") }
  end
end

describe CQL::Sharding::Lookup do
  it "refuses a shard the block makes up" do
    strategy = CQL::Sharding::Lookup.new(%i[eu us]) { |_| :mars }
    expect_raises(ArgumentError, /:mars/) { strategy.shard_for("x") }
  end
end

describe CQL::ShardedSource do
  it "runs unsharded statements on the fiber's shard, else on the default" do
    schema = sharded_schema(:shard_context)
    answered_by(schema).should eq(["s0"])
    CQL.connected_to(shard: :s2) { answered_by(schema) }.should eq(["s2"])
    CQL.connected_to(shard: :s2) { CQL.current_shard }.should eq(:s2)
    CQL.connected_to(shard: :s2) { CQL.connected_to?(shard: :s2) }.should be_true
    CQL.current_shard.should be_nil
  end

  it "refuses a statement it cannot place, without a default" do
    schema = sharded_schema(:shard_no_default, default: nil)
    error = expect_raises(CQL::ShardNotSelectedError, /:s0, :s1, :s2/) { answered_by(schema) }
    error.shards.should eq(%i[s0 s1 s2])
    expect_raises(ArgumentError, /No connection source for shard :s9/) { CQL.connected_to(shard: :s9) { answered_by(schema) } }
  end

  it "refuses a nested sharded source, an unknown default and mixed adapters" do
    inner = CQL::ShardedSource.new({:a => CQL::DatabaseSource.new(DB.open("sqlite3::memory:")).as(CQL::ConnectionSource)})
    expect_raises(ArgumentError, /shard of another/) { CQL::ShardedSource.new({:a => inner.as(CQL::ConnectionSource)}) }
    expect_raises(ArgumentError, /each shard its own RoutedSource/) { CQL::RoutedSource.new(writing: inner) }
    expect_raises(ArgumentError, /no shard :b/) { CQL::ShardedSource.new({:a => CQL::DatabaseSource.new(DB.open("sqlite3::memory:")).as(CQL::ConnectionSource)}, default: :b) }
  end

  it "routes a statement on a sharded table by the key in its WHERE" do
    schema = sharded_schema(:shard_where)
    schema.insert.into(:orders).values(tenant_id: 4, body: "four").commit
    schema.insert.into(:orders).values(tenant_id: 5, body: "five").commit
    orders_on(:shard_where, :s1).should eq(["four"])
    orders_on(:shard_where, :s2).should eq(["five"])

    schema.query.from(:orders).select(:body).where(tenant_id: 4).all(String).should eq(["four"])
    schema.query.from(:orders).select(:body).where { (orders.tenant_id == 5) & (orders.body != "x") }.all(String).should eq(["five"])
    schema.query.from(:orders).select(:body).where(tenant_id: [1, 4, 7]).all(String).should eq(["four"])
    schema.query.from(:orders).select(:body).where { (orders.tenant_id == 4) | (orders.tenant_id == 7) }.all(String).should eq(["four"])
    shards_of { schema.query.from(:orders).where(tenant_id: 5).count.get(Int64) }.should eq([:s2])
  end

  it "routes first and the counts that wrap the query in an outer one by the inner query's key" do
    ShardModelsDB.insert.into(:orders).values(tenant_id: 5, body: "five").commit
    ShardModelsDB.insert.into(:orders).values(tenant_id: 5, body: "again").commit

    shards_of { ShardModelsDB.query.from(:orders).select(:body).where(tenant_id: 5).order(:id).first(String).should eq("five") }
      .should eq([:s2])
    shards_of { ShardOrder.where(tenant_id: 5).limit(1).count.should eq(1) }.should eq([:s2])
    shards_of { ShardOrder.where(tenant_id: 5).cache_version.should start_with("2") }.should eq([:s2])
  end

  it "refuses a statement whose key is missing or reaches several shards" do
    schema = sharded_schema(:shard_missing)
    error = expect_raises(CQL::ShardKeyMissingError, /:orders.*:tenant_id/) { schema.query.from(:orders).count.get(Int64) }
    error.shards.should eq(%i[s0 s1 s2])
    error = expect_raises(CQL::ShardKeyMissingError, /shards :s1, :s2/) { schema.query.from(:orders).where(tenant_id: [4, 5]).count.get(Int64) }
    error.shards.should eq(%i[s1 s2])
    expect_raises(CQL::ShardKeyMissingError) { schema.query.from(:orders).where { (orders.tenant_id == 4) | (orders.body == "x") }.count.get(Int64) }
    expect_raises(CQL::ShardKeyMissingError) { schema.update.table(:orders).set(body: "x").commit }
    expect_raises(CQL::ShardKeyMissingError) { schema.delete.from(:orders).commit }
  end

  it "reads one shard of several inside connected_to(shard:), and refuses a key for another shard" do
    schema = sharded_schema(:shard_explicit)
    schema.insert.into(:orders).values(tenant_id: 4, body: "four").commit
    CQL.connected_to(shard: :s1) { schema.query.from(:orders).select(:body).all(String) }.should eq(["four"])
    CQL.connected_to(shard: :s1) { schema.query.from(:orders).select(:body).where(tenant_id: [4, 5]).all(String) }.should eq(["four"])
    error = expect_raises(CQL::CrossShardError, /shard :s2.*connected_to chose shard :s1/) do
      CQL.connected_to(shard: :s1) { schema.query.from(:orders).where(tenant_id: 5).count.get(Int64) }
    end
    error.expected.should eq(:s1)
    error.actual.should eq(:s2)
  end

  it "routes inserts by their rows and refuses rows for several shards" do
    schema = sharded_schema(:shard_insert)
    schema.insert.into(:orders).values(tenant_id: 1, body: "a").values(tenant_id: 4, body: "b").commit
    orders_on(:shard_insert, :s1).should eq(["a", "b"])
    expect_raises(CQL::CrossShardError, /insert into :orders/) do
      schema.insert.into(:orders).values(tenant_id: 1, body: "a").values(tenant_id: 2, body: "b").commit
    end
    CQL.connected_to(shard: :s0) do
      expect_raises(CQL::CrossShardError) { schema.insert.into(:orders).values(tenant_id: 1, body: "c").commit }
    end
    orders_on(:shard_insert, :s1).should eq(["a", "b"])
    orders_on(:shard_insert, :s2).should be_empty
  end

  it "updates and deletes on the key's shard, and refuses changing the key" do
    schema = sharded_schema(:shard_write)
    schema.insert.into(:orders).values(tenant_id: 2, body: "two").commit
    schema.update.table(:orders).set(body: "deux").where(tenant_id: 2).commit
    orders_on(:shard_write, :s2).should eq(["deux"])
    expect_raises(ArgumentError, /shard key/) { schema.update.table(:orders).set(tenant_id: 5).where(tenant_id: 2).commit }
    schema.delete.from(:orders).where(tenant_id: 2).commit
    orders_on(:shard_write, :s2).should be_empty
  end

  it "routes a join of sharded tables by either key, and refuses keys on two shards" do
    schema = sharded_schema(:shard_join)
    schema.insert.into(:orders).values(tenant_id: 4, body: "four").commit
    schema.insert.into(:lines).values(tenant_id: 4, order_id: 1).commit
    query = schema.query.from(:orders).join(:lines) { |j| j.lines.order_id.eq(j.orders.id) }.select(orders: [:body])
    query.where { lines.tenant_id == 4 }.all(String).should eq(["four"])
    expect_raises(CQL::CrossShardError, /key of :orders picks/) do
      schema.query.from(:orders).join(:lines) { |j| j.lines.order_id.eq(j.orders.id) }
        .where { (orders.tenant_id == 4) & (lines.tenant_id == 5) }.count.get(Int64)
    end
  end

  it "keeps a transaction on its shard and refuses a statement for another" do
    schema = sharded_schema(:shard_tx)
    schema.transaction do
      schema.insert.into(:orders).values(tenant_id: 3, body: "in tx").commit
      answered_by(schema).should eq(["s0"])
      error = expect_raises(CQL::CrossShardError, /shard :s1: the transaction began on shard :s0/) do
        schema.insert.into(:orders).values(tenant_id: 4, body: "other").commit
      end
      error.expected.should eq(:s0)
      expect_raises(CQL::CrossShardError) { CQL.connected_to(shard: :s2) { answered_by(schema) } }
    end
    orders_on(:shard_tx, :s0).should eq(["in tx"])
    orders_on(:shard_tx, :s1).should be_empty
    CQL.connected_to(shard: :s1) { schema.transaction { answered_by(schema) } }.should eq(["s1"])
  end

  it "keeps roles per shard" do
    uris = shard_files(:shard_roles)
    replica = spec_sqlite_uri("shard_roles_replica.db")
    DB.open(replica) do |db|
      db.exec("DROP TABLE IF EXISTS notes")
      db.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)")
      db.exec("INSERT INTO notes (body) VALUES ('s1 replica')")
    end
    routed = CQL::RoutedSource.new(writing: CQL::DatabaseSource.new(DB.open(uris[:s1])), reading: CQL::DatabaseSource.new(DB.open(replica)))
    sources = {
      :s0 => CQL::DatabaseSource.new(DB.open(uris[:s0])).as(CQL::ConnectionSource),
      :s1 => routed.as(CQL::ConnectionSource),
      :s2 => CQL::DatabaseSource.new(DB.open(uris[:s2])).as(CQL::ConnectionSource),
    }
    schema = sharded_schema(:shard_roles_schema, sources: sources)
    CQL.connected_to(shard: :s1) { answered_by(schema) }.should eq(["s1"])
    CQL.connected_to(shard: :s1, role: :reading) { answered_by(schema) }.should eq(["s1 replica"])
    CQL.connected_to(shard: :s1) { CQL.connected_to(role: :reading) { answered_by(schema) } }.should eq(["s1 replica"])
  end

  it "reports the shard in telemetry and carries it into a promise" do
    schema = sharded_schema(:shard_telemetry)
    shards_of { answered_by(schema) }.should eq([:s0])
    shards_of { CQL.connected_to(shard: :s2) { answered_by(schema) } }.should eq([:s2])
    CQL.connected_to(shard: :s2) { CQL.async { answered_by(schema) } }.await.should eq(["s2"])
  end

  it "leaves the write prevention of the blocks around a shard-only block" do
    schema = sharded_schema(:shard_prevent)
    CQL.while_preventing_writes do
      CQL.connected_to(shard: :s1) do
        expect_raises(CQL::ReadOnlyError) { schema.insert.into(:orders).values(tenant_id: 4, body: "x").commit }
      end
    end
    CQL.connected_to(role: :reading) { CQL.connected_to(shard: :s1) { CQL.preventing_writes? } }.should be_true
    expect_raises(ArgumentError, /role:, a shard:/) { CQL.connected_to { } }
  end

  it "routes sub-queries, CTEs, derived tables and unions by the keys inside them" do
    schema = sharded_schema(:shard_nested)
    schema.insert.into(:orders).values(tenant_id: 5, body: "five").commit
    schema.insert.into(:lines).values(tenant_id: 5, order_id: 1).commit
    inner = -> { schema.query.from(:orders).select(:id).where(tenant_id: 5) }

    schema.query.from(:lines).select(:order_id).where { lines.order_id.in(inner.call) }.all(Int64).should eq([1_i64])
    schema.query.from(:lines).select(:order_id).where { exists?(inner.call) }.all(Int64).should eq([1_i64])
    schema.query.from(inner.call, as: :picked).select(:id).all(Int64).should eq([1_i64])
    schema.query.with(:picked, inner.call).from(:picked).select(:id).all(Int64).should eq([1_i64])
    shards_of { schema.query.from(:notes).select(:body).where { notes.id.in(inner.call) }.all(String) }.should eq([:s2])

    one = schema.query.from(:orders).select(:body).where(tenant_id: 5)
    one.union(schema.query.from(:orders).select(:body).where(tenant_id: 8)).all(String).should eq(["five"])
    expect_raises(CQL::CrossShardError) do
      one.union(schema.query.from(:orders).select(:body).where(tenant_id: 4)).all(String)
    end
    expect_raises(CQL::ShardKeyMissingError) do
      schema.query.from(:notes).select(:body).where { notes.id.in(schema.query.from(:orders).select(:id)) }.all(String)
    end
    expect_raises(CQL::CrossShardError) do
      schema.query.from(:lines).where(tenant_id: 4).where { lines.order_id.in(inner.call) }.count.get(Int64)
    end
  end

  it "routes a delete with USING (SQLite has none, so only its routing) and a cached statement by its table" do
    schema = sharded_schema(:shard_using)
    schema.insert.into(:orders).values(tenant_id: 5, body: "five").commit
    delete = schema.delete.from(:notes).using(:orders).where { orders.tenant_id == 5 }
    CQL::Sharding.shard_for(schema, schema.source.as(CQL::ShardedSource), delete.shard_scope.not_nil!).should eq(:s2)
    template = CQL::StatementTemplate.new(schema, :orders, "SELECT body FROM orders WHERE id = ?", [0_i64.as(DB::Any)], 0)
    expect_raises(CQL::ShardKeyMissingError) { template.bind(1_i64).get(String) }
    CQL.connected_to(shard: :s2) { template.bind(1_i64).get(String) }.should eq("five")
  end

  it "refuses keys that contradict each other, and lets a key matching nothing follow the others" do
    schema = sharded_schema(:shard_conflicts)
    expect_raises(CQL::CrossShardError, /also picks/) do
      schema.query.from(:orders).where { (orders.tenant_id == 1) & (orders.tenant_id == 2) }.count.get(Int64)
    end
    expect_raises(CQL::CrossShardError, /does not reach/) do
      schema.query.from(:orders).join(:lines) { |j| j.lines.order_id.eq(j.orders.id) }
        .where { orders.tenant_id.in([1, 2]) & (lines.tenant_id == 3) }.count.get(Int64)
    end
    schema.query.from(:orders).join(:lines) { |j| j.lines.order_id.eq(j.orders.id) }
      .where { orders.tenant_id.in([] of Int64) & (lines.tenant_id == 5) }.count.get(Int64).should eq(0)
    CQL.connected_to(shard: :s0) do
      expect_raises(CQL::CrossShardError, /connected_to chose shard :s0/) do
        schema.query.from(:orders).where(tenant_id: [4, 5]).count.get(Int64)
      end
    end
  end

  it "asks for a shard when a transaction begins outside one" do
    schema = sharded_schema(:shard_tx_none, default: nil)
    expect_raises(CQL::ShardNotSelectedError, /this transaction/) { schema.transaction { } }
    with_default = sharded_schema(:shard_tx_default)
    with_default.transaction do
      expect_raises(CQL::CrossShardError, /open the transaction inside CQL.connected_to\(shard: \.\.\.\)/) do
        with_default.insert.into(:orders).values(tenant_id: 4, body: "x").commit
      end
    end
  end

  it "refuses an upsert that rewrites the key" do
    schema = sharded_schema(:shard_upsert)
    insert = schema.insert.into(:orders).values(id: 1, tenant_id: 4, body: "x").on_conflict(:id)
    expect_raises(ArgumentError, /shard key/) { insert.do_update(tenant_id: 5).commit }
    schema.insert.into(:orders).values(id: 1, tenant_id: 4, body: "y").on_conflict(:id).do_update(:body).commit
    orders_on(:shard_upsert, :s1).should eq(["y"])
  end

  it "keeps each fiber on its own shard" do
    schema = sharded_schema(:shard_fibers)
    done = Channel(Array(String)).new
    %i[s0 s1 s2].each do |shard|
      spawn do
        seen = [] of String
        CQL.connected_to(shard: shard) do
          5.times do
            seen.concat(answered_by(schema))
            Fiber.yield
          end
        end
        done.send(seen)
      end
    end
    results = Array.new(3) { done.receive }
    results.map(&.uniq).sort!.should eq([["s0"], ["s1"], ["s2"]])
  end

  it "validates declarations and keys" do
    schema = sharded_schema(:shard_declare)
    expect_raises(CQL::UnknownColumnError) { schema.shard_by :orders, :tenantid, TENANT_SHARD }
    expect_raises(ArgumentError, /lacks: s9/) { schema.shard_by :orders, :tenant_id, CQL::Sharding::Hash.new(%i[s0 s9]) }
    expect_raises(ArgumentError, /integer or string keys/) { CQL::Sharding::Hash.new(%i[a]).shard_for(1.5) }
    expect_raises(ArgumentError, /overlap at 50/) { CQL::Sharding::Range.new({(0_i64..100_i64) => :a, (50_i64..) => :b}) }
    expect_raises(ArgumentError, /a role, a shard/) { CQL.connected_to? }
  end

  it "places an INSERT ... SELECT only by connected_to(shard:), and checks key changes on the written table only" do
    schema = sharded_schema(:shard_insert_select)
    schema.insert.into(:orders).values(tenant_id: 1, body: "one").commit
    copy = -> { schema.insert.into(:orders).query(schema.query.from(:orders).select(:tenant_id, :body).where(tenant_id: 1)) }
    expect_raises(CQL::ShardKeyMissingError, /:orders/) { copy.call.commit }
    CQL.connected_to(shard: :s1) { copy.call.commit }
    orders_on(:shard_insert_select, :s1).should eq(["one", "one"])

    schema.update.table(:notes).set(body: "seen").where { notes.id.in(schema.query.from(:orders).select(:id).where(tenant_id: 1)) }.commit
    CQL.connected_to(shard: :s1) { answered_by(schema) }.should eq(["seen"])
    schema.query.from(:orders).where { ((orders.tenant_id == 1) & (orders.tenant_id == 2)) | (orders.tenant_id == 4) }
      .count.get(Int64).should eq(0)
  end
end

describe "A model with shard_by" do
  it "writes a has_one on the new record's shard" do
    order = ShardOrderWithLine.new(4, "lined").tap(&.save!)
    other = ShardOrderWithLine.new(4, "assigned").tap(&.save!)
    # The key is not in the association's own SELECT, so the shard is named
    CQL.connected_to(shard: order.record_shard) do
      order.create_line(tenant_id: 4_i64).order_id.should eq(order.id)
      other.line = ShardLine.new(4)
    end

    ShardLine.where(tenant_id: 4, order_id: [order.id!, other.id!]).count.should eq(2)
  end

  it "saves, reads, updates, reloads and deletes each record on its own shard" do
    order = ShardOrder.new(tenant_id: 10, body: "ten")
    order.save!.should be_true
    order.record_shard.should eq(:s1)
    orders_on(:shard_models, :s1).should contain("ten")

    created = ShardOrder.create!(tenant_id: 11_i64, body: "eleven")
    created.record_shard.should eq(:s2)
    orders_on(:shard_models, :s2).should contain("eleven")

    found = ShardOrder.where(tenant_id: 10).first.not_nil!
    found.body = "ten, changed"
    shards_of { found.save! }.uniq.should eq([:s1])
    orders_on(:shard_models, :s1).should contain("ten, changed")

    shards_of { found.update!(body: "ten, again") }.uniq.should eq([:s1])
    order.reload!.body.should eq("ten, again")

    shards_of { created.delete!.should be_true }.uniq.should eq([:s2])
    orders_on(:shard_models, :s2).should_not contain("eleven")
  end

  it "refuses a save that changes the shard key, and leaves the row where it was" do
    order = ShardOrder.create!(tenant_id: 13_i64, body: "thirteen")
    order.tenant_id = 14
    expect_raises(ArgumentError, /changes tenant_id, the shard key/) { order.save! }
    orders_on(:shard_models, :s1).should contain("thirteen")
    order.tenant_id = 13
    order.save!.should be_true
  end

  it "finds by id alone only inside connected_to(shard:)" do
    order = ShardOrder.create!(tenant_id: 16_i64, body: "sixteen")
    expect_raises(CQL::ShardKeyMissingError) { ShardOrder.find(order.id!) }
    CQL.connected_to(shard: order.record_shard) { ShardOrder.find!(order.id!).body }.should eq("sixteen")
  end

  it "runs a record's writes on its shard with dirty tracking, and checks the declared key" do
    tracked = ShardTrackedOrder.where(tenant_id: 16).first.not_nil!
    tracked.body = "sixteen, tracked"
    shards_of { tracked.save! }.uniq.should eq([:s1])
    orders_on(:shard_models, :s1).should contain("sixteen, tracked")

    expect_raises(ArgumentError, /says shard_by :body, but :orders is sharded by :tenant_id/) do
      ShardMisdeclaredOrder.new(tenant_id: 17, body: "x").save!
    end
  end

  it "keeps a struct record's key, takes the key of create!(attrs) from its attributes, and locks optimistically" do
    value = ShardOrderValue.new(tenant_id: 19, body: "nineteen")
    value.save!.should be_true
    value.record_shard.should eq(:s1)
    copy = ShardOrderValue.where(tenant_id: 19).first.not_nil!
    copy.tenant_id = 20
    expect_raises(ArgumentError, /changes tenant_id/) { copy.save! }

    expect_raises(ArgumentError, /nil/i) { ShardOrder.create!({:body => "no key"} of Symbol => DB::Any) }

    locked = ShardLockedOrder.where(tenant_id: 19).first.not_nil!
    locked.body = "nineteen, locked"
    shards_of { locked.save! }.uniq.should eq([:s1])
    locked.lock_version.should eq(2)
    orders_on(:shard_models, :s1).should contain("nineteen, locked")
  end

  it "refuses a record of another shard inside a transaction, and forgets the key of a rolled-back insert" do
    other = ShardOrder.create!(tenant_id: 21_i64, body: "twenty-one") # s0
    CQL.connected_to(shard: :s1) do
      ShardModelsDB.transaction do
        other.body = "moved?"
        expect_raises(CQL::CrossShardError) { other.save! }
      end
    end
    orders_on(:shard_models, :s0).should contain("twenty-one")

    fresh = ShardOrder.new(tenant_id: 23, body: "rolled back") # s2
    CQL.connected_to(shard: :s2) do
      ShardModelsDB.transaction do
        fresh.save!
        raise DB::Rollback.new
      end
    end
    fresh.new_record?.should be_true
    fresh.tenant_id = 24 # a new key: the insert goes to its shard, not the rolled-back row's
    fresh.save!.should be_true
    fresh.record_shard.should eq(:s0)
    orders_on(:shard_models, :s0).should contain("rolled back")
  end
end
