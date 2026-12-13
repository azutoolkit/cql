require "../spec_helper"

# Not `CQL::Migration(V)` subclasses: those register themselves in the global `CQL::Migrator.migrations`.
abstract class RevertSpecMigration < CQL::BaseMigration
  # What the `reversible` blocks ran, in order.
  class_getter events = [] of String

  def note(name : String) : Nil
    reversible do |dir|
      dir.up { RevertSpecMigration.events << "up #{name}" }
      dir.down { RevertSpecMigration.events << "down #{name}" }
    end
  end
end

class RevertSpecCreate < RevertSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :revert_posts do
      primary :id, Int64
      text :title
      text :legacy, null: true
    end
    add_index :revert_posts, :title
  end
end

class RevertSpecTags < RevertSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    create_table :revert_tags do
      primary :id, Int64
      text :name
    end
    add_index :revert_tags, :name, unique: true
    note "tags"
  end
end

# Versions 3 repeat below: those classes are never given to the same migrator.
# Undoes two changes of the first migration, and adds a column of its own.
class RevertSpecBlock < RevertSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    note "before"
    revert do
      note "first"
      add_column :revert_posts, :legacy, String, null: true
      add_index :revert_posts, :title
      note "last"
    end
    add_column :revert_posts, :slug, String, null: true
    note "after"
  end
end

class RevertSpecClass < RevertSpecMigration
  def self.version : Int64
    4_i64
  end

  def change
    revert RevertSpecTags
  end
end

class RevertSpecNested < RevertSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    revert do
      revert { add_column :revert_posts, :slug, String, null: true }
    end
  end
end

class RevertSpecIrreversible < RevertSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    add_column :revert_posts, :slug, String, null: true
    revert do
      add_column :revert_posts, :legacy, String, null: true
      drop_table :revert_tags
    end
  end
end

class RevertSpecExecute < RevertSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    revert { execute "DELETE FROM revert_posts" }
  end
end

# Undoes the creation of one table and the drop of another.
class RevertSpecTables < RevertSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    revert do
      drop_table :revert_archive do
        primary :id, Int64
        text :title
      end
      create_table :revert_tags do
        primary :id, Int64
        text :name
      end
    end
  end
end

# Its second undo fails in the database: the column it removes is not there.
class RevertSpecFailsHalfway < RevertSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    revert do
      add_column :revert_posts, :missing, String, null: true
      add_column :revert_posts, :legacy, String, null: true
    end
  end
end

class RevertSpecHandWritten < RevertSpecMigration
  def self.version : Int64
    2_i64
  end

  def up
    schema.exec("CREATE TABLE revert_plain (id INTEGER PRIMARY KEY)")
  end

  def down
    schema.exec("DROP TABLE revert_plain")
  end
end

class RevertSpecRevertsHandWritten < RevertSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    revert RevertSpecHandWritten
  end
end

# `revert` in directions written by hand.
class RevertSpecInUpAndDown < RevertSpecMigration
  def self.version : Int64
    3_i64
  end

  def up
    revert { add_index :revert_posts, :title }
  end

  def down
    add_index :revert_posts, :title
  end
end

class RevertSpecOnlyUp < RevertSpecMigration
  def self.version : Int64
    5_i64
  end

  def up
    schema.exec("CREATE TABLE revert_plain (id INTEGER PRIMARY KEY)")
  end
end

class RevertSpecRevertsOnlyUp < RevertSpecMigration
  def self.version : Int64
    6_i64
  end

  def change
    revert RevertSpecOnlyUp
  end
end

private def with_revert_migrator(*migrations : CQL::BaseMigration.class, &)
  original = CQL::Migrator.migrations
  db_file = File.join(Dir.tempdir, "cql_migration_revert_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:migration_revert, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    RevertSpecMigration.events.clear
    CQL::Migrator.migrations = migrations.to_a.map(&.as(CQL::BaseMigration.class))
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false)), schema
  ensure
    CQL::Migrator.migrations = original
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

private def revert_tables(schema : CQL::Schema) : Array(String)
  schema.database.tables.reject(&.includes?("schema_migrations"))
end

private def revert_declared(schema : CQL::Schema) : Array(Symbol)
  schema.tables.keys.reject(&.to_s.includes?("schema_migrations")).sort!
end

describe "CQL::Migration#revert" do
  describe "with a block" do
    it "undoes the block's changes, last first, when the migration is applied" do
      with_revert_migrator(RevertSpecCreate, RevertSpecBlock) do |migrator, schema|
        migrator.up
        db = schema.database
        db.columns(:revert_posts).map(&.name).should eq(%w[id title slug])
        db.index?(:revert_posts, [:title]).should be_false
        schema.tables[:revert_posts].columns.keys.should eq(%i[id title slug])
        RevertSpecMigration.events.should eq(["up before", "down last", "down first", "up after"])
      end
    end

    it "runs the block as written, at its place, when the migration is rolled back" do
      with_revert_migrator(RevertSpecCreate, RevertSpecBlock) do |migrator, schema|
        migrator.up
        RevertSpecMigration.events.clear
        migrator.rollback

        db = schema.database
        db.columns(:revert_posts).map(&.name).should eq(%w[id title legacy])
        db.index?(:revert_posts, [:title]).should be_true
        schema.tables[:revert_posts].columns.keys.should eq(%i[id title legacy])
        RevertSpecMigration.events.should eq(["down after", "up first", "up last", "down before"])
        migrator.applied_migrations.map(&.version).should eq([1_i64])
      end
    end

    it "applies the changes of a revert inside a revert" do
      with_revert_migrator(RevertSpecCreate, RevertSpecNested) do |migrator, schema|
        migrator.up
        schema.database.column?(:revert_posts, :slug).should be_true
        migrator.rollback
        schema.database.column?(:revert_posts, :slug).should be_false
      end
    end

    it "refuses a change with no inverse before anything of the block runs, and the migration leaves nothing" do
      with_revert_migrator(RevertSpecCreate, RevertSpecTags, RevertSpecIrreversible) do |migrator, schema|
        migrator.up(2)
        raised = expect_raises(CQL::IrreversibleMigration) { migrator.up }
        raised.message.to_s.should contain("drop_table :revert_tags cannot be reversed")

        schema.database.columns(:revert_posts).map(&.name).should eq(%w[id title legacy])
        schema.tables[:revert_posts].columns.keys.should eq(%i[id title legacy])
        revert_tables(schema).should eq(%w[revert_posts revert_tags])
        migrator.applied_migrations.map(&.version).sort!.should eq([1_i64, 2_i64])
      end
    end
  end

  describe "with a block, further" do
    it "refuses an execute in the block when applied" do
      with_revert_migrator(RevertSpecCreate, RevertSpecExecute) do |migrator, _schema|
        migrator.up(1)
        raised = expect_raises(CQL::IrreversibleMigration) { migrator.up }
        raised.message.to_s.should contain("execute cannot be reversed")
        migrator.applied_migrations.map(&.version).should eq([1_i64])
      end
    end

    it "drops a table the block creates and creates one it drops, with their declarations, both ways" do
      with_revert_migrator(RevertSpecCreate, RevertSpecTags, RevertSpecTables) do |migrator, schema|
        migrator.up
        revert_tables(schema).should eq(%w[revert_archive revert_posts])
        revert_declared(schema).should eq(%i[revert_archive revert_posts])
        schema.tables[:revert_archive].columns.keys.should eq(%i[id title])

        migrator.rollback
        revert_tables(schema).should eq(%w[revert_posts revert_tags])
        revert_declared(schema).should eq(%i[revert_posts revert_tags])
      end
    end

    it "leaves the database and the declarations as they were when an undo fails in the database" do
      with_revert_migrator(RevertSpecCreate, RevertSpecFailsHalfway) do |migrator, schema|
        migrator.up(1)
        expect_raises(Exception, /missing/) { migrator.up }

        schema.database.columns(:revert_posts).map(&.name).should eq(%w[id title legacy])
        schema.tables[:revert_posts].columns.keys.should eq(%i[id title legacy])
        migrator.applied_migrations.map(&.version).should eq([1_i64])
      end
    end

    it "works in an up written by hand" do
      with_revert_migrator(RevertSpecCreate, RevertSpecInUpAndDown) do |migrator, schema|
        migrator.up
        schema.database.index?(:revert_posts, [:title]).should be_false
        migrator.rollback
        schema.database.index?(:revert_posts, [:title]).should be_true
      end
    end
  end

  describe "with a migration" do
    it "runs the down and the up a migration wrote by hand" do
      with_revert_migrator(RevertSpecCreate, RevertSpecHandWritten, RevertSpecRevertsHandWritten) do |migrator, schema|
        migrator.up
        revert_tables(schema).should eq(%w[revert_posts])
        migrator.rollback
        revert_tables(schema).should eq(%w[revert_plain revert_posts])
      end
    end

    it "undoes that migration when applied, and applies it again when rolled back" do
      with_revert_migrator(RevertSpecCreate, RevertSpecTags, RevertSpecClass) do |migrator, schema|
        migrator.up
        revert_tables(schema).should eq(%w[revert_posts])
        revert_declared(schema).should eq(%i[revert_posts])
        RevertSpecMigration.events.should eq(["up tags", "down tags"])

        migrator.rollback
        revert_tables(schema).should eq(%w[revert_posts revert_tags])
        revert_declared(schema).should eq(%i[revert_posts revert_tags])
        schema.database.index?(:revert_tags, [:name], unique: true).should be_true
        RevertSpecMigration.events.last.should eq("up tags")
        migrator.applied_migrations.map(&.version).sort!.should eq([1_i64, 2_i64])
      end
    end

    it "refuses a migration that only defines up, naming it" do
      with_revert_migrator(RevertSpecOnlyUp, RevertSpecRevertsOnlyUp) do |migrator, schema|
        migrator.up(1)
        raised = expect_raises(CQL::IrreversibleMigration) { migrator.up }
        raised.message.to_s.should contain("RevertSpecOnlyUp cannot be reversed")
        revert_tables(schema).should eq(%w[revert_plain])
        migrator.applied_migrations.map(&.version).should eq([5_i64])
      end
    end
  end
end
