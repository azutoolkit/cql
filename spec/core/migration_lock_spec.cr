require "../spec_helper"
require "log/spec"

# MySQL's session lock, run on SQLite through a dialect whose two statements write what they were asked to a table
# and answer what the spec chooses: no MySQL server is needed for the flow, and GET_LOCK itself is not executed here.
private class SessionLockDialect < ::Expression::MySqlDialect
  property answer : String = "1"
  property released : String = "1"
  property database : String = "shop"

  def current_database_sql : String?
    "SELECT '#{database}'"
  end

  def session_lock_sql : String?
    "INSERT INTO lock_log (event, name, wait) VALUES ('take', ?, ?) RETURNING #{answer}"
  end

  def session_unlock_sql : String?
    "INSERT INTO lock_log (event, name) VALUES ('release', ?) RETURNING #{released}"
  end
end

# Not `CQL::Migration(V)` subclasses: those register themselves in the global `CQL::Migrator.migrations`.
abstract class LockSpecMigration < CQL::BaseMigration
  getter schema : CQL::Schema

  def initialize(@schema : CQL::Schema); end

  def up
    schema.exec("INSERT INTO lock_log (event) VALUES ('#{self.class.name.lchop("LockSpec").downcase}')")
  end

  def down
    schema.exec("INSERT INTO lock_log (event) VALUES ('undo')")
  end
end

{% for name, version in {First: 31, Alone: 32, Last: 33} %}
  class LockSpec{{name.id}} < LockSpecMigration
    def self.version : Int64
      {{version}}_i64
    end

    {% if name.id == "Alone" %}
      def self.ddl_transaction? : Bool
        false
      end
    {% end %}
  end
{% end %}

# SQLite underneath, with the stand-in dialect: DDL is not transactional, as on MySQL.
private class SessionLockSchema < CQL::Schema
  getter dialect : SessionLockDialect = SessionLockDialect.new
end

private def with_lock_schema(schema_class = SessionLockSchema, pool : Int32 = 5, &)
  path = File.tempname("cql-lock", ".db")
  schema = schema_class.new(:lock_spec, "sqlite3://#{path}?max_pool_size=#{pool}", CQL::Adapter::SQLite)
  begin
    schema.exec("CREATE TABLE lock_log (id INTEGER PRIMARY KEY, event TEXT NOT NULL, name TEXT, wait INTEGER)")
    yield schema
  ensure
    schema.close
    File.delete?(path)
  end
end

private def lock_on(schema, timeout : Time::Span? = 60.seconds, table = :cql_schema_migrations)
  config = CQL::MigratorConfig.new(migration_table_name: table, auto_sync: false, lock_timeout: timeout)
  CQL::MigrationLock.new(schema, config)
end

private def log(schema) : Array({String, String?, Int64?})
  schema.exec_query(&.query_all("SELECT event, name, wait FROM lock_log ORDER BY id", as: {String, String?, Int64?}))
end

private def work(schema) : Nil
  schema.exec("INSERT INTO lock_log (event) VALUES ('work')")
end

describe CQL::MigrationLock do
  it "asks MySQL for a session lock and gives it back" do
    dialect = CQL::Adapter::MySql.dialect
    dialect.session_lock_sql.should eq("SELECT GET_LOCK(?, ?)")
    dialect.session_unlock_sql.should eq("SELECT RELEASE_LOCK(?)")
    dialect.current_database_sql.should eq("SELECT DATABASE()")
    {CQL::Adapter::Postgres, CQL::Adapter::SQLite, CQL::Adapter::CockroachDB}.each do |adapter|
      adapter.dialect.session_lock_sql.should be_nil
    end
  end

  it "takes the lock before the work and releases it after, by the records table's name" do
    with_lock_schema do |schema|
      in_flight = 0
      lock_on(schema).hold do
        work(schema)
        in_flight = schema.source.pool_stats.in_flight # the lock's connection stays out while the work borrows others
      end
      in_flight.should eq(1)
      schema.source.pool_stats.in_flight.should eq(0)
      log(schema).should eq([{"take", "cql_migrations:shop:cql_schema_migrations", 60_i64}, {"work", nil, nil},
                             {"release", "cql_migrations:shop:cql_schema_migrations", nil}])
    end
  end

  it "releases the lock when the work raises, and undoes nothing of its own" do
    with_lock_schema do |schema|
      expect_raises(Exception, "boom") { lock_on(schema).hold { raise "boom" } }
      log(schema).map(&.[0]).should eq(%w[take release])
    end
  end

  it "runs nothing when the wait runs out" do
    with_lock_schema do |schema|
      schema.dialect.answer = "0"
      error = expect_raises(CQL::Migrator::Error, "Another migrator holds the migration lock on cql_schema_migrations; gave up after 2.0 s") do
        lock_on(schema, timeout: 1500.milliseconds).hold { work(schema) }
      end
      error.message.to_s.should contain("ran nothing")
      log(schema).should eq([{"take", "cql_migrations:shop:cql_schema_migrations", 2_i64}])
    end
  end

  it "does not advise removing a timeout that is not set" do
    with_lock_schema do |schema|
      schema.dialect.answer = "0"
      error = expect_raises(CQL::Migrator::Error, "although MigratorConfig#lock_timeout sets no bound") do
        lock_on(schema, timeout: nil).hold { work(schema) }
      end
      error.message.to_s.should_not contain("set it to nil")
      log(schema).should eq([{"take", "cql_migrations:shop:cql_schema_migrations", 31_536_000_i64}])
    end
  end

  it "keeps the databases of one server apart, since its lock names are shared by all of them" do
    with_lock_schema do |schema|
      schema.dialect.database = "tenant_b"
      lock_on(schema).hold { }
      log(schema).map(&.[1]).uniq!.should eq(["cql_migrations:tenant_b:cql_schema_migrations"])
    end
  end

  it "closes the lock's connection when the release fails, so the server frees the lock" do
    with_lock_schema do |schema|
      schema.dialect.released = "no_such_column"
      Log.capture("*", level: :warn) do |logs|
        lock_on(schema).hold { work(schema) }
        logs.check(:warn, /could not be confirmed as held.*another migrator may have run/)
      end
      log(schema).map(&.[0]).should eq(%w[take work])
      schema.source.pool_stats.in_flight.should eq(0)
      schema.dialect.released = "1"
      lock_on(schema).hold { }
      log(schema).map(&.[0]).should eq(%w[take work take release])
    end
  end

  it "finishes the run when the lock was lost on the way, and says so in the log" do
    with_lock_schema do |schema|
      schema.dialect.released = "0"
      Log.capture("*", level: :warn) do |logs|
        lock_on(schema).hold { work(schema) }
        logs.check(:warn, /cql_migrations:shop:cql_schema_migrations could not be confirmed as held/)
      end
      log(schema).map(&.[0]).should eq(%w[take work release])
    end
  end

  it "closes the connection that failed to take the lock, and passes the error on" do
    with_lock_schema do |schema|
      schema.dialect.answer = "no_such_column"
      expect_raises(Exception, "no_such_column") { lock_on(schema).hold { work(schema) } }
      schema.source.pool_stats.in_flight.should eq(0)
      schema.dialect.answer = "1"
      lock_on(schema).hold { work(schema) }
      log(schema).map(&.[0]).should eq(%w[take work release])
    end
  end

  it "says so when the database cannot take the lock at all" do
    with_lock_schema do |schema|
      schema.dialect.answer = "NULL"
      expect_raises(CQL::Migrator::Error, "could not take the migration lock") { lock_on(schema).hold { work(schema) } }
      log(schema).map(&.[0]).should eq(%w[take])
    end
  end

  it "does not wait for itself when a migrator is built inside a run" do
    with_lock_schema do |schema|
      lock = lock_on(schema)
      lock.hold { lock_on(schema).hold { work(schema) } }
      log(schema).map(&.[0]).should eq(%w[take work release])
      lock.hold { }
      log(schema).map(&.[0]).should eq(%w[take work release take release])
    end
  end

  it "waits whole seconds, at least one, and without a practical bound when there is no timeout" do
    with_lock_schema do |schema|
      lock_on(schema, timeout: 1500.milliseconds).session_wait_seconds.should eq(2)
      lock_on(schema, timeout: 1.millisecond).session_wait_seconds.should eq(1)
      lock_on(schema, timeout: nil).session_wait_seconds.should eq(31_536_000)
    end
  end

  it "keeps the lock name within MySQL's 64 characters, still one per records table" do
    with_lock_schema do |schema|
      long = lock_on(schema, table: :aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_one).session_name("shop")
      other = lock_on(schema, table: :aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_two).session_name("shop")
      long.size.should eq(64)
      long.should_not eq(other)
      lock_on(schema, table: :Ledger).session_name("Shop").should eq("cql_migrations:Shop:ledger")
      lock_on(schema, table: :"shop.ledger").session_name("shop").should eq("cql_migrations:shop:ledger")
      lock_on(schema).session_name("x" * 27).size.should eq(64) # exactly at the limit: kept whole
      lock_on(schema).session_name("x" * 27).should end_with(":cql_schema_migrations")
    end
  end

  it "refuses a pool of one connection, which would wait for itself" do
    with_lock_schema(pool: 1) do |schema|
      expect_raises(CQL::Migrator::Error, "Raise it to 2 or more") { lock_on(schema).hold { work(schema) } }
      config = CQL::MigratorConfig.new(auto_sync: false, session_lock: false)
      CQL::MigrationLock.new(schema, config).hold { work(schema) }
      log(schema).map(&.[0]).should eq(%w[work])
    end
  end

  it "takes no session lock where the dialect has none" do
    with_lock_schema(CQL::Schema) do |schema|
      lock_on(schema).hold { work(schema) }
      log(schema).map(&.[0]).should eq(%w[work])
    end
  end
end

describe CQL::Migrator do
  it "holds the session lock while it creates its table, and refuses a caller's transaction first" do
    with_lock_schema do |schema|
      migrator = CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false))
      log(schema).map(&.[0]).should eq(%w[take release])
      expect_raises(CQL::DialectError, "MySQL") { schema.transaction { CQL::Migrator.new(schema, migrator.config) } }
      log(schema).map(&.[0]).should eq(%w[take release])
    end
  end

  it "holds it for each batch of a run; a migration without a DDL transaction is checked and recorded under it, and runs outside" do
    with_lock_schema do |schema|
      original = CQL::Migrator.migrations
      migrator = CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false))
      begin
        CQL::Migrator.migrations = [LockSpecFirst, LockSpecAlone, LockSpecLast] of CQL::BaseMigration.class
        migrator.up
        log(schema).map(&.[0]).should eq(%w[take release take first release take release alone take release take last release])
        migrator.down(1)
        log(schema).map(&.[0]).last(3).should eq(%w[take undo release])
      ensure
        CQL::Migrator.migrations = original
      end
    end
  end
end
