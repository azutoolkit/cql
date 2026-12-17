require "../spec_helper"

abstract class StatusSpecMigration < CQL::BaseMigration
  def up
  end

  def down
  end
end

class StatusSpecFirst < StatusSpecMigration
  def self.version : Int64
    10_i64
  end
end

class StatusSpecFirstAgain < StatusSpecMigration
  def self.version : Int64
    10_i64
  end
end

class StatusSpecSecond < StatusSpecMigration
  def self.version : Int64
    20_i64
  end
end

class StatusSpecThird < StatusSpecMigration
  def self.version : Int64
    30_i64
  end
end

private def with_status_migrator(migrations : Array(CQL::BaseMigration.class), &)
  original = CQL::Migrator.migrations
  db_file = File.join(Dir.tempdir, "cql_migrator_status_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:migrator_status, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    CQL::Migrator.migrations = migrations
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false))
  ensure
    CQL::Migrator.migrations = original
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

private ALL_STATUS = [StatusSpecThird, StatusSpecFirst, StatusSpecSecond] of CQL::BaseMigration.class

describe "CQL::Migrator#status" do
  it "lists every migration oldest first, applied or pending" do
    with_status_migrator(ALL_STATUS) do |migrator|
      migrator.status.map { |row| {row.version, row.name, row.state.to_s} }.should eq([
        {10_i64, "StatusSpecFirst", "Pending"},
        {20_i64, "StatusSpecSecond", "Pending"},
        {30_i64, "StatusSpecThird", "Pending"},
      ])

      migrator.up(2)
      rows = migrator.status
      rows.map(&.state.to_s).should eq(%w[Applied Applied Pending])
      rows.select(&.pending?).map(&.name).should eq(["StatusSpecThird"])
      rows.count(&.applied?).should eq(2)
    end
  end

  it "keeps a row for an applied version whose class is no longer loaded" do
    with_status_migrator(ALL_STATUS) do |migrator|
      migrator.up
      CQL::Migrator.migrations = [StatusSpecFirst, StatusSpecThird] of CQL::BaseMigration.class

      migrator.status.map { |row| {row.version, row.name, row.state.to_s} }.should eq([
        {10_i64, "StatusSpecFirst", "Applied"},
        {20_i64, "StatusSpecSecond", "Missing"},
        {30_i64, "StatusSpecThird", "Applied"},
      ])
      migrator.status.count(&.missing?).should eq(1)
    end
  end

  it "lists each ledger row of a version no class has, also when two rows share it" do
    with_status_migrator(ALL_STATUS) do |migrator|
      migrator.up(1)
      migrator.schema.exec("DROP INDEX IF EXISTS idx_cql_schema_migrations_version")
      table = migrator.config.migration_table_name
      unique = migrator.schema.database.table(table).columns.find!(&.name.==("version")).unique?
      CQL::Migrator.migrations = [StatusSpecSecond] of CQL::BaseMigration.class
      migrator.status.map { |row| {row.version, row.state.to_s} }.should eq([{10_i64, "Missing"}, {20_i64, "Pending"}])
      next if unique # the ledger's own UNIQUE rules a second row out here
      migrator.schema.exec("INSERT INTO #{table} (name, version) VALUES ('Twin', 10)")
      migrator.status.map(&.name).should eq(["StatusSpecFirst", "Twin", "StatusSpecSecond"])
    end
  end

  it "raises, like pending_migrations, when two loaded migrations share a version" do
    with_status_migrator(ALL_STATUS) do |migrator|
      CQL::Migrator.migrations = [StatusSpecFirst, StatusSpecFirst] of CQL::BaseMigration.class
      expect_raises(CQL::Migrator::Error, "share version 10") { migrator.status }
    end
  end

  it "prints a table whose borders line up, whatever the names and marks" do
    with_status_migrator(ALL_STATUS) do |migrator|
      migrator.up(1)
      io = IO::Memory.new
      migrator.print_status(io)
      widths = io.to_s.lines.reject(&.empty?).map(&.gsub(/\e\[[0-9;]*m/, "").size)
      widths.uniq.size.should eq(1)
      widths.size.should eq(7) # three borders, the header and three rows
    end
  end

  it "is empty with nothing registered and nothing applied, and prints nothing then" do
    with_status_migrator([] of CQL::BaseMigration.class) do |migrator|
      migrator.status.should be_empty
      io = IO::Memory.new
      migrator.print_status(io)
      io.to_s.should be_empty
    end
  end

  it "prints one row per migration with the mark of its state" do
    with_status_migrator(ALL_STATUS) do |migrator|
      migrator.up(1)
      CQL::Migrator.migrations = [StatusSpecSecond] of CQL::BaseMigration.class
      io = IO::Memory.new
      migrator.print_status(io)
      lines = io.to_s.lines.select(&.includes?("StatusSpec"))
      lines.size.should eq(2)
      lines[0].should contain("?")
      lines[0].should contain("StatusSpecFirst")
      lines[1].should contain("⏱")
      lines[1].should contain("StatusSpecSecond")
    end
  end

  describe "#pending? and #check_pending!" do
    it "answers whether a loaded migration is not applied, and raises naming each one" do
      with_status_migrator(ALL_STATUS) do |migrator|
        migrator.up(1)
        migrator.pending?.should be_true
        error = expect_raises(CQL::PendingMigrationError) { migrator.check_pending! }
        error.pending.should eq([{20_i64, "StatusSpecSecond"}, {30_i64, "StatusSpecThird"}])
        error.message.should eq("Migration error: 2 migrations are pending: StatusSpecSecond (20), StatusSpecThird (30). " \
                                "Apply them with Migrator#up, or the migrate task.")
        error.should be_a(CQL::MigrationError)

        migrator.up(1)
        error = expect_raises(CQL::PendingMigrationError) { migrator.check_pending! }
        error.message.to_s.should contain("1 migration is pending: StatusSpecThird (30).")
      end
    end

    it "does not count an applied version whose class is no longer loaded" do
      with_status_migrator(ALL_STATUS) do |migrator|
        migrator.up
        CQL::Migrator.migrations = [StatusSpecFirst, StatusSpecThird] of CQL::BaseMigration.class
        migrator.pending?.should be_false
        migrator.check_pending!.should be_nil
      end
    end

    it "raises like pending_migrations when two loaded migrations share a version" do
      with_status_migrator(ALL_STATUS) do |migrator|
        CQL::Migrator.migrations = [StatusSpecFirst, StatusSpecFirstAgain] of CQL::BaseMigration.class
        expect_raises(CQL::Migrator::Error) { migrator.pending? }
        expect_raises(CQL::Migrator::Error) { migrator.check_pending! }
      end
    end

    it "passes when every loaded migration is applied" do
      with_status_migrator(ALL_STATUS) do |migrator|
        migrator.up
        migrator.pending?.should be_false
        migrator.check_pending!.should be_nil
      end
    end
  end
end
