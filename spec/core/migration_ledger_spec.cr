require "../spec_helper"

# Not a `CQL::Migration(V)` subclass: those register themselves in the global `CQL::Migrator.migrations`.
class LedgerMigration < CQL::BaseMigration
  class_property runs = 0

  def self.version : Int64
    1_i64
  end

  def up
    self.class.runs += 1
    schema.exec("CREATE TABLE ledger_things (id INTEGER)")
  end

  def down
    schema.exec("DROP TABLE ledger_things")
  end
end

private def with_ledger_schema(&)
  original = CQL::Migrator.migrations
  db_file = File.join(Dir.tempdir, "cql_ledger_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:ledger_spec, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    LedgerMigration.runs = 0
    CQL::Migrator.migrations = [LedgerMigration] of CQL::BaseMigration.class
    yield schema
  ensure
    CQL::Migrator.migrations = original
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

private def ledger_config(table : Symbol? = nil) : CQL::MigratorConfig
  table ? CQL::MigratorConfig.new(auto_sync: false, migration_table_name: table) : CQL::MigratorConfig.new(auto_sync: false)
end

private def tables(schema : CQL::Schema) : Array(String)
  schema.with_connection(&.query_all("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name", as: String))
end

private DEFAULT_LEDGER_DDL = "CREATE TABLE cql_schema_migrations (id INTEGER PRIMARY KEY, name TEXT, " \
                             "version BIGINT UNIQUE, created_at TEXT, updated_at TEXT)"

describe "the migrations table" do
  it "has one default name, in MigratorConfig and in every environment of CQL.configure" do
    CQL::MigratorConfig.new.migration_table_name.should eq(:cql_schema_migrations)
    config = CQL::Configure::Config.new
    config.migrations_table.should eq(:cql_schema_migrations)
    %w[production test development staging].map { |env| config.migrator_config_for(env).migration_table_name }.uniq!
      .should eq([:cql_schema_migrations])
  end

  it "is cql_schema_migrations in a fresh database" do
    with_ledger_schema do |schema|
      migrator = CQL::Migrator.new(schema, ledger_config)

      migrator.config.migration_table_name.should eq(:cql_schema_migrations)
      tables(schema).should eq(["cql_schema_migrations"])
    end
  end

  {:schema_migrations, :test_migrations}.each do |earlier|
    it "stays #{earlier} in a database migrated under that earlier default, and nothing runs again" do
      with_ledger_schema do |schema|
        CQL::Migrator.new(schema, ledger_config(earlier)).up
        LedgerMigration.runs.should eq(1)

        migrator = CQL::Migrator.new(schema, ledger_config)
        migrator.up

        migrator.config.migration_table_name.should eq(earlier)
        migrator.pending_migrations.should be_empty
        LedgerMigration.runs.should eq(1)
        tables(schema).should eq(["ledger_things", earlier.to_s])
        CQL::Migrator.ready?(schema, ledger_config).should be_true
      end
    end
  end

  it "ignores a schema_migrations table that is not CQL's ledger, such as another tool's" do
    with_ledger_schema do |schema|
      schema.exec("CREATE TABLE schema_migrations (version VARCHAR(255) PRIMARY KEY)")

      migrator = CQL::Migrator.new(schema, ledger_config)

      migrator.config.migration_table_name.should eq(:cql_schema_migrations)
      tables(schema).should eq(["cql_schema_migrations", "schema_migrations"])
    end
  end

  it "stays with the earlier ledger when cql_schema_migrations exists but holds no row" do
    with_ledger_schema do |schema|
      CQL::Migrator.new(schema, ledger_config(:schema_migrations)).up
      schema.exec(DEFAULT_LEDGER_DDL)

      migrator = CQL::Migrator.new(schema, ledger_config)
      migrator.up

      migrator.config.migration_table_name.should eq(:schema_migrations)
      LedgerMigration.runs.should eq(1)
    end
  end

  it "uses cql_schema_migrations once it holds a row, or when the earlier ledger holds none either" do
    with_ledger_schema do |schema|
      CQL::Migrator.new(schema, ledger_config(:schema_migrations))
      schema.exec(DEFAULT_LEDGER_DDL)
      CQL::Migrator.new(schema, ledger_config).config.migration_table_name.should eq(:cql_schema_migrations)

      schema.exec("INSERT INTO schema_migrations (name, version) VALUES ('Old', 9)")
      schema.exec("INSERT INTO cql_schema_migrations (name, version) VALUES ('LedgerMigration', 1)")
      CQL::Migrator.new(schema, ledger_config).config.migration_table_name.should eq(:cql_schema_migrations)
    end
  end

  it "uses a name the application sets, whatever else is there" do
    with_ledger_schema do |schema|
      CQL::Migrator.new(schema, ledger_config(:schema_migrations))

      CQL::Migrator.new(schema, ledger_config(:my_ledger)).config.migration_table_name.should eq(:my_ledger)
    end
  end
end
