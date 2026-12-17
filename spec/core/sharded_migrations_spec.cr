require "../spec_helper"

# Three SQLite files behind one ShardedSource without a default shard, so nothing reaches a shard unless the
# migrator picks it.

# A BaseMigration, so it stays out of the global registry other specs read.
class ShardMigWidgets < CQL::BaseMigration
  def self.version : Int64
    901_i64
  end

  def change
    create_table :widgets do
      primary :id, Int64
      text :name
    end
  end
end

# A BaseMigration, so it stays out of the global registry other specs read.
class ShardMigColor < CQL::BaseMigration
  def self.version : Int64
    902_i64
  end

  def change
    add_column :widgets, :color, String, null: true
  end
end

# A BaseMigration, so it stays out of the global registry other specs read.
class ShardMigFlaky < CQL::BaseMigration
  def self.version : Int64
    903_i64
  end

  class_property fail_on : Symbol? = nil

  def up
    raise "flaky on #{CQL.current_shard}" if CQL.current_shard == self.class.fail_on
    schema.exec("CREATE TABLE flaky (id INTEGER PRIMARY KEY)")
  end

  def down
    schema.exec("DROP TABLE flaky")
  end
end

private SHARD_MIGRATIONS = [ShardMigWidgets, ShardMigColor] of CQL::BaseMigration.class

private def shard_mig_files(name : String) : Hash(Symbol, String)
  %i[s0 s1 s2].to_h do |shard|
    path = File.join(Dir.tempdir, "cql_#{name}_#{shard}_#{Process.pid}_#{Random::Secure.hex(4)}.db")
    {shard, "sqlite3://#{path}"}
  end
end

private def with_sharded_migrator(migrations : Array(CQL::BaseMigration.class), &)
  original = CQL::Migrator.migrations
  uris = shard_mig_files("sharded_migrations")
  sources = uris.transform_values { |uri| CQL::DatabaseSource.new(DB.open(uri)).as(CQL::ConnectionSource) }
  schema = CQL::Schema.new(:sharded_migrations, uris[:s0], CQL::Adapter::SQLite, source: CQL::ShardedSource.new(sources))
  begin
    CQL::Migrator.migrations = migrations
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false, output: IO::Memory.new)), uris, schema
  ensure
    CQL::Migrator.migrations = original
    ShardMigFlaky.fail_on = nil
    schema.close
    uris.each_value { |uri| File.delete(uri.lchop("sqlite3://")) rescue nil }
  end
end

private def columns_of(uri : String, table : String) : Array(String)
  DB.open(uri) { |db| db.query_all("SELECT name FROM pragma_table_info(?)", table, as: String) }
end

private def ledger_of(uri : String) : Array(Int64)
  DB.open(uri) { |db| db.query_all("SELECT version FROM cql_schema_migrations ORDER BY version", as: Int64) }
end

private def states(migrator : CQL::Migrator) : Array({Symbol?, Int64, String})
  migrator.status.map { |row| {row.shard, row.version, row.state.to_s} }
end

describe "CQL::Migrator on a sharded schema" do
  it "applies every migration on every shard, each with its own ledger" do
    with_sharded_migrator(SHARD_MIGRATIONS) do |migrator, uris|
      migrator.pending?.should be_true
      migrator.up
      uris.each_value do |uri|
        columns_of(uri, "widgets").should eq(%w[id name color])
        ledger_of(uri).should eq([901_i64, 902_i64])
      end
      migrator.pending?.should be_false
      states(migrator).should eq(%i[s0 s1 s2].flat_map { |shard| [{shard, 901_i64, "Applied"}, {shard, 902_i64, "Applied"}] })
    end
  end

  it "migrates one shard inside connected_to(shard:), and reports the shard that is behind" do
    with_sharded_migrator(SHARD_MIGRATIONS) do |migrator, uris, schema|
      migrator.up
      CQL.connected_to(shard: :s2) { migrator.rollback }
      columns_of(uris[:s2], "widgets").should eq(%w[id name])
      columns_of(uris[:s1], "widgets").should eq(%w[id name color])

      migrator.pending_migrations.should eq([ShardMigColor] of CQL::BaseMigration.class)
      states(migrator).select { |row| row[2] == "Pending" }.should eq([{:s2, 902_i64, "Pending"}])
      expect_raises(CQL::PendingMigrationError, /ShardMigColor/) { migrator.check_pending! }
      CQL::Migrator.ready?(schema, CQL::MigratorConfig.new(auto_sync: false)).should be_false
      CQL.connected_to(shard: :s0) { CQL::Migrator.ready?(schema, CQL::MigratorConfig.new(auto_sync: false)) }.should be_true

      output = IO::Memory.new
      migrator.print_status(output)
      output.to_s.should contain("ShardMigColor (:s2)")

      migrator.up
      ledger_of(uris[:s2]).should eq([901_i64, 902_i64])
      CQL::Migrator.ready?(schema, CQL::MigratorConfig.new(auto_sync: false)).should be_true
    end
  end

  it "rolls back and redoes on each shard" do
    with_sharded_migrator(SHARD_MIGRATIONS) do |migrator, uris|
      migrator.up
      migrator.redo
      uris.each_value { |uri| ledger_of(uri).should eq([901_i64, 902_i64]) }
      migrator.down_to(901_i64)
      uris.each_value { |uri| columns_of(uri, "widgets").should eq(%w[id name]) }
      migrator.up_to(902_i64)
      migrator.down
      uris.each_value { |uri| ledger_of(uri).should be_empty }
    end
  end

  it "stops at the shard that fails, naming it, and keeps what the shards before it applied" do
    with_sharded_migrator(SHARD_MIGRATIONS + [ShardMigFlaky] of CQL::BaseMigration.class) do |migrator, uris|
      ShardMigFlaky.fail_on = :s1
      error = expect_raises(CQL::ShardMigrationError, /shard :s1 failed.*flaky on s1/) { migrator.up }
      error.shard.should eq(:s1)
      error.cause.try(&.message).should eq("flaky on s1")

      ledger_of(uris[:s0]).should eq([901_i64, 902_i64, 903_i64])
      ledger_of(uris[:s1]).should be_empty # its three migrations shared one DDL transaction
      ledger_of(uris[:s2]).should be_empty

      ShardMigFlaky.fail_on = nil
      migrator.up
      uris.each_value { |uri| ledger_of(uri).should eq([901_i64, 902_i64, 903_i64]) }
    end
  end

  it "runs the migrate, pending and status tasks on every shard" do
    with_sharded_migrator(SHARD_MIGRATIONS) do |_, uris, schema|
      config = CQL::MigratorConfig.new(auto_sync: false, output: IO::Memory.new)
      io = IO::Memory.new
      CQL::Tasks.run(["pending"], uris[:s0], CQL::Adapter::SQLite, io, config) { schema }.should eq(1)
      CQL::Tasks.run(["migrate"], uris[:s0], CQL::Adapter::SQLite, io, config) { schema }.should eq(0)
      uris.each_value { |uri| ledger_of(uri).should eq([901_i64, 902_i64]) }
      CQL::Tasks.run(["pending"], uris[:s0], CQL::Adapter::SQLite, io, config) { schema }.should eq(0)
      status = IO::Memory.new
      CQL::Tasks.run(["status"], uris[:s0], CQL::Adapter::SQLite, status, config) { schema }.should eq(0)
      status.to_s.should contain("ShardMigColor (:s2)")
    end
  end

  it "keeps the declarations a shard's migrations reached when the last shard had nothing to run" do
    with_sharded_migrator(SHARD_MIGRATIONS) do |migrator, _, schema|
      CQL.connected_to(shard: :s2) { migrator.up }
      schema.tables.delete(:widgets) # a fresh process: nothing declared
      migrator.up                    # s0 and s1 apply, s2 has nothing to run
      schema.tables[:widgets].columns.keys.should eq(%i[id name color])
    end
  end

  it "reports the pool of the shard a statement would run on" do
    uris = shard_mig_files("sharded_pool_stats")
    sources = {
      :s0 => CQL::DatabaseSource.new(DB.open("#{uris[:s0]}?max_pool_size=3")).as(CQL::ConnectionSource),
      :s1 => CQL::DatabaseSource.new(DB.open("#{uris[:s1]}?max_pool_size=1")).as(CQL::ConnectionSource),
    }
    source = CQL::ShardedSource.new(sources)
    begin
      source.pool_stats.max.should eq(3)
      CQL.connected_to(shard: :s1) { source.pool_stats.max }.should eq(1)
    ensure
      source.close
      uris.each_value { |uri| File.delete(uri.lchop("sqlite3://")) rescue nil }
    end
  end
end
