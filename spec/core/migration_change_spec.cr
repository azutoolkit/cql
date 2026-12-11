require "../spec_helper"

# Not `CQL::Migration(V)` subclasses: those register themselves in the global `CQL::Migrator.migrations`.
abstract class ChangeSpecMigration < CQL::BaseMigration
  # What the `reversible` blocks ran, in order.
  class_getter events = [] of String
end

class ChangeSpecCreate < ChangeSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :change_posts do
      primary :id, Int64
      text :title
      integer :legacy, null: true
    end
    reversible do |dir|
      dir.up { ChangeSpecMigration.events << "up: after create" }
      dir.down { ChangeSpecMigration.events << "down: before drop" }
    end
    change_table :change_posts do
      add_column :slug, String, null: true
      remove_column :legacy, Int32, null: true
      add_column :views, Int32, null: true
      rename_column :views, :view_count
    end
    # SQLite refuses to drop an indexed column: the down only works when the index goes first.
    add_index :change_posts, :slug, unique: true
    rename_table :change_posts, :change_articles
    reversible do |dir|
      dir.up { execute "INSERT INTO change_articles (title, slug) VALUES ('first', 'first')" }
      dir.down do
        ChangeSpecMigration.events << "down: #{schema.database.columns(:change_articles).map(&.name).join(",")}"
        execute "DELETE FROM change_articles"
      end
    end
  end
end

class ChangeSpecDropWithDefinition < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    drop_table :change_articles do
      primary :id, Int64
      text :title
      text :slug, null: true
      integer :view_count, null: true
      index :slug, unique: true, name: "idx_change_posts_slug"
    end
  end
end

# Its rollback first puts a table in the way, without the column the index of the one it creates again needs.
class ChangeSpecDropThenBlocked < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    drop_table :change_articles do
      primary :id, Int64
      text :slug, null: true
      index :slug
    end
    reversible do |dir|
      dir.down { execute "CREATE TABLE change_articles (id INTEGER)" }
    end
  end
end

class ChangeSpecDropBare < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    create_table :change_tags do
      primary :id, Int64
    end
    drop_table :change_articles
  end
end

class ChangeSpecExecute < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    add_column :change_articles, :score, Int32, null: true
    execute "UPDATE change_articles SET score = 1"
  end
end

class ChangeSpecUntypedRemove < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    add_column :change_articles, :score, Int32, null: true
    remove_column :change_articles, :view_count
  end
end

class ChangeSpecFailingUndo < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    reversible do |dir|
      dir.down { raise "cannot undo the data" }
    end
    add_column :change_articles, :score, Int32, null: true
  end
end

class ChangeSpecRenameThenChange < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    rename_table :change_articles, :change_stories
    change_table :change_stories do
      add_column :score, Int32, null: true
      rename_column :score, :points
    end
    change_table :change_missing do
      add_column :never, Int32, null: true
    end if ChangeSpecMigration.events.includes?("break the recording")
  end
end

class ChangeSpecRenameColumn < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    rename_column :change_articles, :title, :headline
  end
end

# The first change names the table as it is no longer called once the migration ran.
class ChangeSpecChangeThenRename < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    add_column :change_articles, :score, Int32, null: true
    rename_table :change_articles, :change_stories
  end
end

class ChangeSpecRenameInBlock < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    change_table(:change_articles) { rename_table :change_stories }
  end
end

# Never connects: its rollback is recorded, with the inverse of every verb, and stops at the first undo.
class ChangeSpecEveryVerb < ChangeSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    rename_table :change_items, :change_things
    add_column :change_things, :slug, String, null: true
    remove_column :change_things, :legacy, Int32, null: true
    rename_column :change_things, :name, :label
    change_column :change_things, :price, Int64, from: Int32
    add_index :change_things, :slug, unique: true
    remove_index :change_things, :label
    add_foreign_key :change_things, :owner_id, references: :change_owners
    remove_foreign_key :change_things, columns: :owner_id, references: :change_owners
    add_check :change_things, "price > 0"
    remove_check :change_things, "price < 100"
    add_unique :change_things, [:label, :price]
    remove_unique :change_things, [:owner_id, :price]
    change_default :change_things, :price, from: 1, to: 5
    change_null :change_things, :owner_id, false
    rename_index :change_things, :idx_old, :idx_new
    add_reference :change_things, :change_owner, column: :keeper_id, on_delete: :cascade
    add_reference_column :change_things, :holder_id, references: :change_owners
    add_timestamps :change_things
    reversible do |dir|
      dir.down { raise "every verb was recorded" }
    end
  end
end

class ChangeSpecVerbsInUpAndDown < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def up
    add_column :change_articles, :score, Int32, null: true
    create_table :change_tags do
      primary :id, Int64
    end
  end

  def down
    drop_table :change_tags
    remove_column :change_articles, :score
  end
end

# Fails its rollback after the migrations above it were rolled back in the same transaction.
class ChangeSpecStubbornBase < ChangeSpecMigration
  def self.version : Int64
    0_i64
  end

  def up
  end

  def down
    raise "the base stays"
  end
end

class ChangeSpecRegistered < CQL::Migration(987654321)
  def change
    create_table :change_registered do
      primary :id, Int64
    end
  end
end

CQL::Migrator.migrations.reject!(&.==(ChangeSpecRegistered))

class ChangeSpecOnlyUp < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end

  def up
    schema.alter(:change_articles) { add_column :score, Int32, null: true }
  end
end

class ChangeSpecEmpty < ChangeSpecMigration
  def self.version : Int64
    2_i64
  end
end

class ChangeSpecConstraints < ChangeSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :change_owners do
      primary :id, Int64
    end
    create_table :change_items do
      primary :id, Int64
      text :name
      integer :price, default: 1
      bigint :owner_id, null: true
    end
    change_table :change_items do
      add_check "price > 0"
      add_unique [:name, :price]
      change_default :price, from: 1, to: 5
      change_null :name, true
      add_foreign_key :owner_id, references: :change_owners, on_delete: :cascade
    end
    rename_index :change_items, :uq_change_items_name_price, :change_items_name_price
  end
end

private def with_change_migrator(*migrations : CQL::BaseMigration.class, &)
  original = CQL::Migrator.migrations
  db_file = File.join(Dir.tempdir, "cql_migration_change_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:migration_change, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    ChangeSpecMigration.events.clear
    CQL::Migrator.migrations = migrations.to_a.map(&.as(CQL::BaseMigration.class))
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false)), schema
  ensure
    CQL::Migrator.migrations = original
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

private def user_tables(schema : CQL::Schema) : Array(String)
  schema.database.tables.reject(&.includes?("schema_migrations"))
end

# The tables the schema declares, without the migrator's ledger.
private def declared_tables(schema : CQL::Schema) : Array(Symbol)
  schema.tables.keys.reject(&.to_s.includes?("schema_migrations")).sort!
end

# The second migration's `down` must raise *message* and leave everything as the `up`s left it.
private def refuses_to_roll_back(migration : CQL::BaseMigration.class, error : Exception.class, message : String, &) : Nil
  with_change_migrator(ChangeSpecCreate, migration) do |migrator, schema|
    migrator.up
    yield schema
    tables, columns = user_tables(schema), schema.database.columns(:change_articles).map(&.name)
    declared = declared_tables(schema)
    declared_columns = schema.tables[:change_articles].columns.keys

    raised = expect_raises(error) { migrator.rollback }
    raised.message.to_s.should contain(message)

    user_tables(schema).should eq(tables)
    schema.database.columns(:change_articles).map(&.name).should eq(columns)
    declared_tables(schema).should eq(declared)
    schema.tables[:change_articles].columns.keys.should eq(declared_columns)
    migrator.applied_migrations.map(&.version).sort!.should eq([1_i64, 2_i64])
  end
end

describe "CQL::Migration#change" do
  it "applies the changes as written" do
    with_change_migrator(ChangeSpecCreate) do |migrator, schema|
      migrator.up
      db = schema.database
      user_tables(schema).should eq(["change_articles"])
      db.columns(:change_articles).map(&.name).should eq(%w[id title slug view_count])
      db.index?(:change_articles, name: "idx_change_posts_slug", unique: true).should be_true
      schema.exec_query(&.query_one("SELECT title FROM change_articles", as: String)).should eq("first")
      declared_tables(schema).should eq([:change_articles])
      schema.tables[:change_articles].columns.keys.should eq(%i[id title slug view_count])
      ChangeSpecMigration.events.should eq(["up: after create"])
      migrator.applied_migrations.map(&.version).should eq([1_i64])
    end
  end

  it "rolls back by undoing each change, last first" do
    with_change_migrator(ChangeSpecCreate) do |migrator, schema|
      migrator.up
      ChangeSpecMigration.events.clear
      migrator.rollback

      user_tables(schema).should be_empty
      declared_tables(schema).should be_empty
      migrator.applied_migrations.should be_empty
      # The data block ran while the table still had its renamed name and added columns, the other after
      # the columns were back and before the table went.
      ChangeSpecMigration.events.should eq(["down: id,title,slug,view_count", "down: before drop"])
    end
  end

  it "can be applied again after a rollback, and redone" do
    with_change_migrator(ChangeSpecCreate) do |migrator, schema|
      migrator.up
      migrator.rollback
      migrator.up
      migrator.redo
      schema.database.columns(:change_articles).map(&.name).should eq(%w[id title slug view_count])
      schema.exec_query(&.query_one("SELECT COUNT(*) FROM change_articles", as: Int64)).should eq(1)
    end
  end

  it "rolls back a drop_table that says what the table was" do
    with_change_migrator(ChangeSpecCreate, ChangeSpecDropWithDefinition) do |migrator, schema|
      migrator.up
      user_tables(schema).should be_empty
      declared_tables(schema).should be_empty

      migrator.rollback
      schema.database.columns(:change_articles).map(&.name).should eq(%w[id title slug view_count])
      schema.database.index?(:change_articles, name: "idx_change_posts_slug", unique: true).should be_true
      declared_tables(schema).should eq([:change_articles])
    end
  end

  it "changes a table under the name an earlier change gave it, both ways" do
    with_change_migrator(ChangeSpecCreate, ChangeSpecRenameThenChange) do |migrator, schema|
      migrator.up
      schema.database.columns(:change_stories).map(&.name).should eq(%w[id title slug view_count points])
      declared_tables(schema).should eq([:change_stories])

      migrator.rollback
      schema.database.columns(:change_articles).map(&.name).should eq(%w[id title slug view_count])
      declared_tables(schema).should eq([:change_articles])
      schema.tables[:change_articles].columns.keys.should eq(%i[id title slug view_count])
    end
  end

  it "rolls back a rename when the schema already declares the new name" do
    with_change_migrator(ChangeSpecCreate, ChangeSpecRenameColumn) do |migrator, schema|
      migrator.up
      schema.tables[:change_articles].columns.keys.should eq(%i[id slug view_count headline])

      migrator.rollback
      schema.database.columns(:change_articles).map(&.name).should eq(%w[id title slug view_count])
      schema.tables[:change_articles].columns.keys.sort!.should eq(%i[id slug title view_count])
    end
  end

  it "rolls back from a schema declared apart from the migrations, and leaves what it does not declare" do
    with_change_migrator(ChangeSpecCreate, ChangeSpecRenameThenChange) do |migrator, schema|
      migrator.up
      # A fresh process: the application's schema file declares the migrated tables, here only in part.
      schema.tables.delete(:change_stories)
      schema.table :change_stories do
        primary :id, Int64
        text :title
        integer :points, null: true
      end

      migrator.rollback
      schema.database.columns(:change_articles).map(&.name).should eq(%w[id title slug view_count])
      declared_tables(schema).should eq([:change_articles])
      schema.tables[:change_articles].columns.keys.should eq(%i[id title])
    end
  end

  it "refuses, before anything runs, a table that a later change of the migration renames" do
    with_change_migrator(ChangeSpecCreate, ChangeSpecChangeThenRename) do |migrator, schema|
      migrator.up
      raised = expect_raises(CQL::Schema::Error) { migrator.rollback }
      raised.message.to_s.should contain("Table 'change_articles' not found")
      raised.message.to_s.should contain("split the migration, or define up and down")
      schema.database.columns(:change_stories).map(&.name).should eq(%w[id title slug view_count score])
      declared_tables(schema).should eq([:change_stories])
      migrator.applied_migrations.map(&.version).sort!.should eq([1_i64, 2_i64])
    end
  end

  it "refuses a rename_table inside a change_table block, and says what to write" do
    with_change_migrator(ChangeSpecCreate, ChangeSpecRenameInBlock) do |migrator, schema|
      migrator.up
      raised = expect_raises(CQL::Schema::Error) { migrator.rollback }
      raised.message.to_s.should contain("rename with rename_table :old, :new on its own")
      declared_tables(schema).should eq([:change_stories])
      user_tables(schema).should eq(["change_stories"])
    end
  end

  it "forgets a table again when the transaction that undid its drop rolls back" do
    with_change_migrator(ChangeSpecStubbornBase, ChangeSpecCreate, ChangeSpecDropWithDefinition) do |migrator, schema|
      migrator.up
      declared_tables(schema).should be_empty
      expect_raises(Exception, "the base stays") { migrator.down }
      user_tables(schema).should be_empty
      declared_tables(schema).should be_empty
    end
  end

  it "forgets a table whose drop could not be undone" do
    with_change_migrator(ChangeSpecCreate, ChangeSpecDropThenBlocked) do |migrator, schema|
      migrator.up
      expect_raises(Exception, "slug") { migrator.rollback }
      user_tables(schema).should be_empty
      declared_tables(schema).should be_empty
    end
  end

  it "records every verb, with its inverse, without a database" do
    schema = CQL::Schema.new(:change_recorded, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
    schema.table :change_owners do
      primary :id, Int64
    end
    # As the migration left it: renamed, with the renamed column.
    schema.table :change_things do
      primary :id, Int64
      text :label
      bigint :price, default: 5
      bigint :owner_id
    end
    declared = schema.tables[:change_things].columns.keys

    expect_raises(Exception, "every verb was recorded") { ChangeSpecEveryVerb.new(schema).down }
    schema.tables.keys.should eq(%i[change_owners change_things])
    schema.tables[:change_things].columns.keys.should eq(declared)
  end

  it "leaves the migration usable after a rollback that failed while recording" do
    with_change_migrator(ChangeSpecCreate, ChangeSpecRenameThenChange) do |migrator, schema|
      migrator.up
      ChangeSpecMigration.events << "break the recording"
      expect_raises(CQL::Schema::Error, "Table 'change_missing' not found") { migrator.rollback }
      declared_tables(schema).should eq([:change_stories])
      schema.database.columns(:change_stories).map(&.name).should eq(%w[id title slug view_count points])

      ChangeSpecMigration.events.clear
      migrator.rollback
      declared_tables(schema).should eq([:change_articles])
    end
  end

  it "puts the declarations back when a later rollback in the same transaction fails" do
    with_change_migrator(ChangeSpecStubbornBase, ChangeSpecCreate) do |migrator, schema|
      migrator.up
      expect_raises(Exception, "the base stays") { migrator.down }
      user_tables(schema).should eq(["change_articles"])
      declared_tables(schema).should eq([:change_articles])
      schema.tables[:change_articles].columns.keys.should eq(%i[id title slug view_count])
      migrator.applied_migrations.map(&.version).sort!.should eq([0_i64, 1_i64])
    end
  end

  it "forgets a table the schema already declared once the rollback dropped it" do
    with_change_migrator(ChangeSpecCreate) do |migrator, schema|
      schema.table :change_posts do
        primary :id, Int64
      end
      migrator.up
      migrator.rollback
      declared_tables(schema).should be_empty
    end
  end

  it "runs the verbs as written in a hand-written up and down" do
    with_change_migrator(ChangeSpecCreate, ChangeSpecVerbsInUpAndDown) do |migrator, schema|
      migrator.up
      user_tables(schema).should eq(%w[change_articles change_tags])
      schema.database.column?(:change_articles, :score).should be_true
      migrator.rollback
      user_tables(schema).should eq(["change_articles"])
      schema.database.column?(:change_articles, :score).should be_false
      declared_tables(schema).should eq([:change_articles])
    end
  end

  it "works in a CQL::Migration(V) subclass" do
    with_change_migrator(ChangeSpecRegistered) do |migrator, schema|
      migrator.up
      user_tables(schema).should eq(["change_registered"])
      migrator.rollback
      user_tables(schema).should be_empty
    end
  end

  describe "a change with no inverse" do
    it "refuses a drop_table without a definition, before anything runs" do
      with_change_migrator(ChangeSpecCreate, ChangeSpecDropBare) do |migrator, schema|
        migrator.up
        user_tables(schema).should eq(["change_tags"])
        raised = expect_raises(CQL::IrreversibleMigration) { migrator.rollback }
        raised.message.to_s.should contain("drop_table :change_articles cannot be reversed: give the table's definition in a block")
        user_tables(schema).should eq(["change_tags"])
        declared_tables(schema).should eq([:change_tags])
        migrator.applied_migrations.map(&.version).sort!.should eq([1_i64, 2_i64])
      end
    end

    it "refuses an execute outside reversible" do
      refuses_to_roll_back(ChangeSpecExecute, CQL::IrreversibleMigration, "execute cannot be reversed: put it in reversible") { }
    end

    it "refuses a remove_column that does not say the type" do
      refuses_to_roll_back(ChangeSpecUntypedRemove, CQL::IrreversibleMigration, "remove_column :view_count cannot be reversed") { }
    end

    it "puts the declarations back when undoing fails" do
      refuses_to_roll_back(ChangeSpecFailingUndo, Exception, "cannot undo the data") { }
    end
  end

  describe "a migration without change" do
    it "still runs its own up, and refuses to roll back without a down" do
      refuses_to_roll_back(ChangeSpecOnlyUp, CQL::IrreversibleMigration, "ChangeSpecOnlyUp cannot be reversed: define down, or describe the migration in change") { }
    end

    it "raises when it defines neither change nor up" do
      with_change_migrator(ChangeSpecCreate, ChangeSpecEmpty) do |migrator, _schema|
        raised = expect_raises(CQL::MigrationError) { migrator.up }
        raised.message.to_s.should contain("ChangeSpecEmpty defines neither change nor up")
      end
    end
  end

  it "takes every change of a change_table block with the table first" do
    {% begin %}
      {% verbs = CQL::AlterTable.methods.select(&.visibility.==(:public)).reject(&.annotation(Deprecated)).map(&.name.stringify).uniq %}
      {% verbs = verbs.reject { |verb| %w[initialize statements inverse_statements undo_declaration to_sql outside_transaction?].includes?(verb) } %}
      {% migration_verbs = CQL::BaseMigration.methods.map(&.name.stringify) %}
      {{ verbs }}.reject { |verb| {{ migration_verbs }}.includes?(verb) }.should be_empty
      {{ verbs }}.should contain("rename_table")
      {{ verbs }}.should contain("change_null")
      {{ verbs.size }}.should be >= 16
    {% end %}
  end

  describe "on a live PostgreSQL" do
    it "applies and rolls back constraints, defaults and nullability" do
      require_postgres!
      schema = CQL::Schema.new(:migration_change_live, postgres_database_url, CQL::Adapter::Postgres)
      begin
        %w[change_items change_owners].each { |name| schema.exec("DROP TABLE IF EXISTS #{name}") }
        migration = ChangeSpecConstraints.new(schema)
        db = schema.database

        migration.up
        db.checks(:change_items).map(&.condition).should eq(["(price > 0)"])
        db.unique_constraints(:change_items).map(&.name).should eq(["change_items_name_price"])
        db.foreign_keys(:change_items).map(&.references_table).should eq(["change_owners"])
        db.table(:change_items).column(:price).try(&.default).should eq("5")
        db.table(:change_items).column(:name).try(&.null?).should be_true
        schema.tables[:change_items].check_constraints.size.should eq(1)

        migration.down
        db.table?(:change_items).should be_false
        db.table?(:change_owners).should be_false
        schema.tables.should be_empty
      ensure
        %w[change_items change_owners].each { |name| schema.exec("DROP TABLE IF EXISTS #{name}") }
        schema.close
      end
    end
  end
end
