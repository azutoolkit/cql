require "../spec_helper"

# Not `CQL::Migration(V)` subclasses: those register themselves in the global `CQL::Migrator.migrations`.
abstract class StepMigration < CQL::BaseMigration
  # Versions in the order `down` ran.
  class_getter reverted = [] of Int64

  def up
    schema.exec("CREATE TABLE step_migration_#{self.class.version} (id INTEGER)")
  end

  def down
    schema.exec("DROP TABLE step_migration_#{self.class.version}")
    StepMigration.reverted << self.class.version
  end
end

{% for version in 1..5 %}
  class StepMigration{{version}} < StepMigration
    def self.version : Int64
      {{version}}_i64
    end
  end
{% end %}

# Runs its own BEGIN and COMMIT, which SQLite refuses inside a transaction, as PostgreSQL refuses
# CREATE INDEX CONCURRENTLY; takes the place of version 3.
class StepMigrationAlone < StepMigration
  disable_ddl_transaction!
  class_property? fail = false

  def self.version : Int64
    3_i64
  end

  def up
    raise "boom" if self.class.fail?
    schema.with_connection { |connection| connection.exec("BEGIN"); connection.exec("CREATE TABLE step_migration_3 (id INTEGER)"); connection.exec("COMMIT") }
  end

  def down
    raise "boom" if self.class.fail?
    schema.with_connection { |connection| connection.exec("BEGIN"); connection.exec("DROP TABLE step_migration_3"); connection.exec("COMMIT") }
    StepMigration.reverted << self.class.version
  end
end

private ALONE_MIGRATIONS = [StepMigration1, StepMigration2, StepMigrationAlone, StepMigration4, StepMigration5] of CQL::BaseMigration.class

private STEP_MIGRATIONS = [StepMigration1, StepMigration2, StepMigration3, StepMigration4, StepMigration5] of CQL::BaseMigration.class

private def with_step_migrator(migrations = STEP_MIGRATIONS, &)
  original = CQL::Migrator.migrations
  db_file = File.join(Dir.tempdir, "cql_migrator_steps_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:migrator_steps, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    StepMigration.reverted.clear
    CQL::Migrator.migrations = migrations
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false))
  ensure
    CQL::Migrator.migrations = original
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

private def applied_versions(migrator : CQL::Migrator) : Array(Int64)
  migrator.applied_migrations.map(&.version).sort!
end

describe "CQL::Migrator steps" do
  describe "#rollback" do
    it "rolls back the newest applied migration while a newer one is pending" do
      with_step_migrator do |migrator|
        migrator.up_to(4_i64)
        migrator.rollback

        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64])
      end
    end

    it "rolls back one more migration on each call" do
      with_step_migrator do |migrator|
        migrator.up
        migrator.rollback
        migrator.rollback

        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64])
      end
    end

    it "counts only applied migrations towards its steps" do
      with_step_migrator do |migrator|
        migrator.up_to(4_i64)
        migrator.rollback(2)

        applied_versions(migrator).should eq([1_i64, 2_i64])
      end
    end
  end

  describe "#down" do
    it "rolls back every applied migration without an argument" do
      with_step_migrator do |migrator|
        migrator.up_to(3_i64)
        migrator.down

        applied_versions(migrator).should be_empty
      end
    end
  end

  describe "#down_to" do
    it "rolls back the migrations newer than the version, newest first, and keeps the version applied" do
      with_step_migrator do |migrator|
        migrator.up_to(4_i64)
        migrator.down_to(1_i64)

        StepMigration.reverted.should eq([4_i64, 3_i64, 2_i64])
        applied_versions(migrator).should eq([1_i64])
      end
    end

    it "rolls back nothing when the version is the newest applied" do
      with_step_migrator do |migrator|
        migrator.up_to(4_i64)
        migrator.down_to(4_i64)

        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64, 4_i64])
      end
    end

    it "raises for a version no migration has" do
      with_step_migrator do |migrator|
        migrator.up

        expect_raises(CQL::Migrator::Error, "No migration with version 99") { migrator.down_to(99_i64) }
        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64, 4_i64, 5_i64])
      end
    end
  end

  describe "#up" do
    it "applies the next pending migrations, skipping applied ones" do
      with_step_migrator do |migrator|
        migrator.up(1)
        migrator.up(1)

        applied_versions(migrator).should eq([1_i64, 2_i64])
      end
    end
  end

  describe "with an older migration pending behind a newer applied one" do
    it "applies the oldest pending migration with up(1)" do
      with_step_migrator([StepMigration3] of CQL::BaseMigration.class) do |migrator|
        migrator.up
        CQL::Migrator.migrations = STEP_MIGRATIONS
        migrator.up(1)

        applied_versions(migrator).should eq([1_i64, 3_i64])
      end
    end

    it "applies only the pending migrations up to the version with up_to" do
      with_step_migrator([StepMigration3] of CQL::BaseMigration.class) do |migrator|
        migrator.up
        CQL::Migrator.migrations = STEP_MIGRATIONS
        migrator.up_to(2_i64)

        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64])
      end
    end
  end

  describe "#redo" do
    it "re-applies the migration it rolled back while an older one is pending" do
      with_step_migrator([StepMigration3] of CQL::BaseMigration.class) do |migrator|
        migrator.up
        CQL::Migrator.migrations = STEP_MIGRATIONS
        migrator.redo

        StepMigration.reverted.should eq([3_i64])
        applied_versions(migrator).should eq([3_i64])
      end
    end
  end

  describe "an applied migration renamed since it ran" do
    it "loses its record when it is rolled back" do
      with_step_migrator do |migrator|
        migrator.up_to(2_i64)
        migrator.schema.exec("UPDATE cql_schema_migrations SET name = 'OldName' WHERE version = 2")
        migrator.rollback

        StepMigration.reverted.should eq([2_i64])
        applied_versions(migrator).should eq([1_i64])
      end
    end
  end

  describe "an applied version whose migration is not loaded" do
    it "is refused by rollback, down, down_to and redo instead of reverting the one beneath it" do
      with_step_migrator do |migrator|
        migrator.up_to(3_i64)
        CQL::Migrator.migrations = [StepMigration1, StepMigration2] of CQL::BaseMigration.class

        expect_raises(CQL::Migrator::Error, "version 3") { migrator.rollback }
        expect_raises(CQL::Migrator::Error, "version 3") { migrator.down }
        expect_raises(CQL::Migrator::Error, "version 3") { migrator.down_to(1_i64) }
        expect_raises(CQL::Migrator::Error, "version 3") { migrator.redo }
        StepMigration.reverted.should be_empty
        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64])
      end
    end

    it "does not stop a rollback of migrations newer than it" do
      with_step_migrator do |migrator|
        migrator.up_to(3_i64)
        CQL::Migrator.migrations = [StepMigration2, StepMigration3] of CQL::BaseMigration.class
        migrator.rollback(2)

        applied_versions(migrator).should eq([1_i64])
      end
    end
  end

  describe "#up_to" do
    it "applies the pending migrations up to and including the version" do
      with_step_migrator do |migrator|
        migrator.up(1)
        migrator.up_to(3_i64)

        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64])
      end
    end

    it "raises for a version no migration has" do
      with_step_migrator do |migrator|
        expect_raises(CQL::Migrator::Error, "No migration with version 99") { migrator.up_to(99_i64) }
        applied_versions(migrator).should be_empty
      end
    end
  end

  describe "a migration with disable_ddl_transaction!" do
    it "runs outside the batch's transaction, between the migrations before and after it" do
      with_step_migrator(ALONE_MIGRATIONS) do |migrator|
        migrator.up
        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64, 4_i64, 5_i64])
      end
    end

    it "keeps the migrations before it applied, and runs none after it, when it fails" do
      StepMigrationAlone.fail = true
      with_step_migrator(ALONE_MIGRATIONS) do |migrator|
        expect_raises(Exception, "boom") { migrator.up }
        applied_versions(migrator).should eq([1_i64, 2_i64])
      end
    ensure
      StepMigrationAlone.fail = false
    end

    it "is rolled back alone, outside any transaction, between the migrations around it" do
      with_step_migrator(ALONE_MIGRATIONS) do |migrator|
        migrator.up
        migrator.rollback(4)
        StepMigration.reverted.should eq([5_i64, 4_i64, 3_i64, 2_i64])
        applied_versions(migrator).should eq([1_i64])
        migrator.schema.database.table?(:step_migration_3).should be_false
      end
    end

    it "keeps what was rolled back before it when its down fails" do
      with_step_migrator(ALONE_MIGRATIONS) do |migrator|
        migrator.up
        StepMigrationAlone.fail = true
        expect_raises(Exception, "boom") { migrator.rollback(4) }
        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64])
        migrator.schema.database.table?(:step_migration_3).should be_true
      end
    ensure
      StepMigrationAlone.fail = false
    end

    it "is rolled back and applied again by redo" do
      with_step_migrator(ALONE_MIGRATIONS) do |migrator|
        migrator.up(3)
        migrator.redo
        StepMigration.reverted.should eq([3_i64])
        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64])
        migrator.schema.database.table?(:step_migration_3).should be_true
      end
    end

    it "is applied by up(steps) as one of its steps" do
      with_step_migrator(ALONE_MIGRATIONS) do |migrator|
        migrator.up(3)
        applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64])
      end
    end
  end
end

describe "CQL::Migrator reviewed execution" do
  it "applies exactly the pending set and rolls back the named latest migration" do
    with_step_migrator do |migrator|
      migrator.apply_reviewed([] of Int64, [1_i64, 2_i64, 3_i64, 4_i64, 5_i64])
      applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64, 4_i64, 5_i64])
      migrator.apply_reviewed(applied_versions(migrator), [] of Int64, 5_i64)
      applied_versions(migrator).should eq([1_i64, 2_i64, 3_i64, 4_i64])
    end
  end

  it "rejects stale version sets and a rollback of a different latest version" do
    with_step_migrator do |migrator|
      migrator.up_to(2_i64)
      expect_raises(CQL::Error, /changed since review/) do
        migrator.apply_reviewed([] of Int64, [1_i64, 2_i64, 3_i64, 4_i64, 5_i64])
      end
      expect_raises(CQL::Error, /latest applied/) do
        migrator.apply_reviewed([1_i64, 2_i64], [3_i64, 4_i64, 5_i64], 1_i64)
      end
      applied_versions(migrator).should eq([1_i64, 2_i64])
      StepMigration.reverted.should be_empty
    end
  end

  it "rejects nontransactional plans before applying their first migration" do
    with_step_migrator(ALONE_MIGRATIONS) do |migrator|
      expect_raises(CQL::Error, /manual procedure/) do
        migrator.apply_reviewed([] of Int64, [1_i64, 2_i64, 3_i64, 4_i64, 5_i64])
      end
      applied_versions(migrator).should be_empty
    end
  end
end
