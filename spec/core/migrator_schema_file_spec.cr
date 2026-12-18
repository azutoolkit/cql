require "../spec_helper"
require "log/spec"

# Not a `CQL::Migration(V)` subclass: those register themselves in the global `CQL::Migrator.migrations`.
class SchemaFileMigration < CQL::BaseMigration
  def self.version : Int64
    1_i64
  end

  def up
    schema.exec("CREATE TABLE schema_file_widgets (id INTEGER PRIMARY KEY)")
  end

  def down
    schema.exec("DROP TABLE schema_file_widgets")
  end
end

private def with_schema_file_migrator(schema_file : String, **config, &)
  original = CQL::Migrator.migrations
  db_file = File.join(Dir.tempdir, "cql_migrator_schema_file_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:migrator_schema_file, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    CQL::Migrator.migrations = [SchemaFileMigration] of CQL::BaseMigration.class
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(**config.merge(schema_file_path: schema_file, auto_sync: true)))
  ensure
    CQL::Migrator.migrations = original
    schema.close
    [db_file, schema_file].each { |path| File.delete(path) if File.exists?(path) }
  end
end

private def temp_schema_file : String
  File.join(Dir.tempdir, "cql_migrator_schema_file_#{Process.pid}_#{Random::Secure.hex(4)}.cr")
end

describe "CQL::Migrator schema file" do
  it "is not written when the migrator is created" do
    schema_file = temp_schema_file

    with_schema_file_migrator(schema_file) do
      File.exists?(schema_file).should be_false
    end
  end

  it "stays stale after the migrator is created, so verify_schema_consistency reports it" do
    schema_file = temp_schema_file
    File.write(schema_file, "# stale\n")

    with_schema_file_migrator(schema_file) do |migrator|
      File.read(schema_file).should eq("# stale\n")
      migrator.verify_schema_consistency.should be_false
    end
  end

  it "is written after up, with the migrated tables and the migrations table" do
    schema_file = temp_schema_file

    with_schema_file_migrator(schema_file) do |migrator|
      migrator.up

      File.read(schema_file).should contain("table :schema_file_widgets do")
      File.read(schema_file).should contain("table :cql_schema_migrations do")
      migrator.verify_schema_consistency.should be_true
    end
  end

  it "opens the file with the configured header instead of CQL::Schema.define" do
    schema_file = temp_schema_file
    header = "# Generated from the database; do not edit.\nAppDB = Azu::CQL.schema :app_db do"

    with_schema_file_migrator(schema_file, schema_header: header) do |migrator|
      migrator.up

      content = File.read(schema_file)
      content.should start_with("#{header}\n  table :")
      content.should_not contain("CQL::Schema.define")
      content.should contain("table :schema_file_widgets do")
      content.should end_with("end\n")
      migrator.verify_schema_consistency.should be_true

      migrator.down
      File.read(schema_file).should start_with("#{header}\n")
      File.read(schema_file).should_not contain("schema_file_widgets")
    end
  end

  it "reports drift between the default header and a configured one" do
    schema_file = temp_schema_file

    with_schema_file_migrator(schema_file) do |migrator|
      migrator.up
      headed = CQL::MigratorConfig.new(schema_file_path: schema_file, schema_header: "AppDB = Azu::CQL.schema :app_db do")
      CQL::Migrator.new(migrator.schema, headed).verify_schema_consistency.should be_false
    end
  end

  it "takes the header from CQL.configure's migrator config, in every environment" do
    config = CQL::Configure::Config.new
    config.schema_header = "AppDB = Azu::CQL.schema :app_db do"

    config.migrator_config.schema_header.should eq("AppDB = Azu::CQL.schema :app_db do")
    %w[production test development staging].map { |env| config.migrator_config_for(env).schema_header }.uniq!
      .should eq(["AppDB = Azu::CQL.schema :app_db do"])
    CQL::Configure::Config.new.migrator_config.schema_header.should be_nil
  end

  it "refuses a blank header where it is set, before anything migrates" do
    expect_raises(ArgumentError, "header is empty") { CQL::MigratorConfig.new(schema_header: "  ") }
    expect_raises(ArgumentError, "header is empty") { CQL::MigratorConfig.new.schema_header = "\n" }
    expect_raises(ArgumentError, "header is empty") { CQL::Configure::Config.new.schema_header = "" }
  end

  it "keeps the file and logs a warning when the dump fails after up applied the migrations" do
    schema_file = temp_schema_file
    File.write(schema_file, "# kept\n")

    with_schema_file_migrator(schema_file) do |migrator|
      migrator.schema.exec(%(CREATE TABLE "my-table" (id INTEGER PRIMARY KEY)))

      Log.capture("*", level: :warn) do |logs|
        migrator.up
        logs.check(:warn, /not updated after migrating: .*"my-table"/)
      end
      migrator.applied_migrations.map(&.version).should eq([1_i64])
      File.read(schema_file).should eq("# kept\n")
    end
  end

  it "reads the environment variable named by schema_url_env on its uri: line" do
    schema_file = temp_schema_file

    with_schema_file_migrator(schema_file, schema_url_env: "ANALYTICS_DATABASE_URL") do |migrator|
      migrator.up

      File.read(schema_file).should contain("  uri: ENV.fetch(\"ANALYTICS_DATABASE_URL\", ")
    end
  end
end

describe "CQL::Migrator schema file on a pool of one connection" do
  it "is written after up" do
    original = CQL::Migrator.migrations
    db_file = File.join(Dir.tempdir, "cql_migrator_pool_of_one_#{Process.pid}_#{Random::Secure.hex(4)}.db")
    schema_file = temp_schema_file
    schema = CQL::Schema.new(:migrator_pool_of_one, "sqlite3://#{db_file}?initial_pool_size=0&max_pool_size=1&checkout_timeout=0.05", CQL::Adapter::SQLite)
    begin
      CQL::Migrator.migrations = [SchemaFileMigration] of CQL::BaseMigration.class
      CQL::Migrator.new(schema, CQL::MigratorConfig.new(schema_file_path: schema_file, auto_sync: true)).up

      File.read(schema_file).should contain("table :schema_file_widgets do")
    ensure
      CQL::Migrator.migrations = original
      schema.close
      [db_file, schema_file].each { |path| File.delete(path) if File.exists?(path) }
    end
  end
end

describe "CQL::Migrator#update_schema_file" do
  it "closes the connections its dump opens" do
    pending!("needs /proc/self/fd") unless FileHandles.supported?

    schema_file = temp_schema_file
    with_schema_file_migrator(schema_file) do |migrator|
      db_file = migrator.schema.uri.lchop("sqlite3://")
      migrator.update_schema_file
      before = FileHandles.count(db_file)

      3.times { migrator.update_schema_file }

      FileHandles.count(db_file).should eq(before)
    end
  end
end
