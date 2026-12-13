require "../spec_helper"

abstract class ViewsSpecMigration < CQL::BaseMigration
end

class ViewsSpecCreate < ViewsSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :vw_users do
      primary :id, Int64
      text :name
      boolean :active, default: true
    end
    create_view :vw_active_users, "SELECT id, name FROM vw_users WHERE active"
  end
end

class ViewsSpecDrop < ViewsSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    drop_view :vw_active_users, "SELECT id, name FROM vw_users WHERE active"
  end
end

class ViewsSpecDropWithoutQuery < ViewsSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    create_view :vw_names, "SELECT name FROM vw_users"
    drop_view :vw_active_users
  end
end

class ViewsSpecMaterialized < ViewsSpecMigration
  def self.version : Int64
    4_i64
  end

  def change
    create_materialized_view :vw_totals, "SELECT count(*) AS total FROM vw_users", with_data: false
    refresh_materialized_view :vw_totals
  end
end

class ViewsSpecDropMaterialized < ViewsSpecMigration
  def self.version : Int64
    5_i64
  end

  def change
    drop_materialized_view :vw_totals, "SELECT count(*) AS total FROM vw_users", with_data: false
  end
end

class ViewsSpecReplace < ViewsSpecMigration
  def self.version : Int64
    6_i64
  end

  def change
    create_view :vw_active_users, "SELECT id, name FROM vw_users WHERE NOT active", or_replace: true
  end
end

private ACTIVE = "SELECT id, name FROM vw_users WHERE active"

private def view_sql(adapter : CQL::Adapter, node : Expression::Node, quote : Bool = false) : String
  node.accept(Expression::Generator.new(adapter, quote))
end

private def with_views_sqlite(name : Symbol, &)
  db_file = File.join(Dir.tempdir, "cql_views_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(name, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    yield schema
  ensure
    # The SQLite driver raises a failed statement's error once more when its connection closes.
    begin
      schema.close
    rescue SQLite3::Exception
    end
    File.delete(db_file) if File.exists?(db_file)
  end
end

private def with_view_migrations(schema : CQL::Schema, migrations : Array(CQL::BaseMigration.class), &)
  original = CQL::Migrator.migrations
  begin
    CQL::Migrator.migrations = migrations
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :vw_migrations, auto_sync: false))
  ensure
    CQL::Migrator.migrations = original
  end
end

private ALL_ADAPTERS = {CQL::Adapter::SQLite, CQL::Adapter::Postgres, CQL::Adapter::CockroachDB, CQL::Adapter::MySql}

describe "views and materialized views" do
  describe "generated SQL" do
    it "creates and drops a view on every database" do
      ALL_ADAPTERS.each do |adapter|
        view_sql(adapter, Expression::CreateView.new("vw_active_users", ACTIVE)).should eq(
          "CREATE VIEW vw_active_users AS #{ACTIVE}")
        view_sql(adapter, Expression::DropView.new("vw_active_users")).should eq("DROP VIEW vw_active_users")
      end
    end

    it "quotes the name when the schema quotes identifiers" do
      view_sql(CQL::Adapter::Postgres, Expression::CreateView.new("vw_active_users", ACTIVE), quote: true).should eq(
        %(CREATE VIEW "vw_active_users" AS #{ACTIVE}))
      view_sql(CQL::Adapter::MySql, Expression::DropView.new("reports.vw_totals"), quote: true).should eq(
        "DROP VIEW `reports`.`vw_totals`")
    end

    it "replaces a view where the database can" do
      {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB, CQL::Adapter::MySql}.each do |adapter|
        view_sql(adapter, Expression::CreateView.new("vw_active_users", ACTIVE, or_replace: true)).should eq(
          "CREATE OR REPLACE VIEW vw_active_users AS #{ACTIVE}")
      end
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /CREATE OR REPLACE VIEW/) do
        view_sql(CQL::Adapter::SQLite, Expression::CreateView.new("vw_active_users", ACTIVE, or_replace: true))
      end
    end

    it "creates, refreshes and drops a materialized view on PostgreSQL and CockroachDB" do
      {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB}.each do |adapter|
        view_sql(adapter, Expression::CreateView.new("vw_totals", "SELECT 1", materialized: true)).should eq(
          "CREATE MATERIALIZED VIEW vw_totals AS SELECT 1")
        view_sql(adapter, Expression::CreateView.new("vw_totals", "SELECT 1", materialized: true, with_data: false)).should eq(
          "CREATE MATERIALIZED VIEW vw_totals AS SELECT 1\nWITH NO DATA")
        view_sql(adapter, Expression::RefreshMaterializedView.new("vw_totals")).should eq(
          "REFRESH MATERIALIZED VIEW vw_totals")
        view_sql(adapter, Expression::RefreshMaterializedView.new("vw_totals", concurrently: true)).should eq(
          "REFRESH MATERIALIZED VIEW CONCURRENTLY vw_totals")
        view_sql(adapter, Expression::DropView.new("vw_totals", materialized: true)).should eq(
          "DROP MATERIALIZED VIEW vw_totals")
      end
    end

    it "has no replacement of a materialized view" do
      expect_raises(ArgumentError, /or_replace: does not apply to the materialized view vw_totals/) do
        Expression::CreateView.new("vw_totals", "SELECT 1", materialized: true, or_replace: true)
      end
    end

    it "refuses a materialized view on MySQL and SQLite" do
      nodes = [
        Expression::CreateView.new("vw_totals", "SELECT 1", materialized: true),
        Expression::RefreshMaterializedView.new("vw_totals"),
        Expression::DropView.new("vw_totals", materialized: true),
      ] of Expression::Node
      nodes.each do |node|
        expect_raises(CQL::MySqlUnsupportedFeatureError, /materialized views/) { view_sql(CQL::Adapter::MySql, node) }
        expect_raises(CQL::SQLiteUnsupportedFeatureError, /materialized views/) { view_sql(CQL::Adapter::SQLite, node) }
      end
    end

    it "refuses a name that is not an identifier, quoting or not" do
      hostile = "v AS SELECT 1; DROP TABLE users; --"
      [false, true].each do |quote|
        expect_raises(ArgumentError, /Invalid view name/) do
          view_sql(CQL::Adapter::Postgres, Expression::CreateView.new(hostile, "SELECT 1"), quote: quote)
        end
        expect_raises(ArgumentError, /Invalid view name/) do
          view_sql(CQL::Adapter::Postgres, Expression::DropView.new(hostile), quote: quote)
        end
        expect_raises(ArgumentError, /Invalid view name/) do
          view_sql(CQL::Adapter::Postgres, Expression::RefreshMaterializedView.new(hostile), quote: quote)
        end
      end
    end
  end

  describe "the query" do
    it "drops the semicolons that close it and refuses an empty one" do
      Expression::CreateView.new("v", " SELECT 1 ;\n").query.should eq("SELECT 1")
      Expression::CreateView.new("v", "SELECT ';' ; ;").query.should eq("SELECT ';'")
      expect_raises(ArgumentError, /create_view :v needs the view's query/) { Expression::CreateView.new("v", " ; ") }
    end

    it "reads a drop's empty query as none, so that rolling back says what is missing" do
      Expression::DropView.new("v", " ; ").query.should be_nil
      expect_raises(CQL::IrreversibleMigration, /drop_view :v cannot be reversed/) { Expression::DropView.new("v", "").inverse }
    end

    it "takes a query built with CQL that binds nothing, and refuses one that binds a value" do
      with_views_sqlite(:vw_query) do |schema|
        schema.table(:vw_users) do
          primary :id, Int64
          text :name
          boolean :active, default: true
        end
        schema.vw_users.create!
        schema.create_view :vw_names, schema.query.from(:vw_users).select(:name)
        schema.database.view(:vw_names).definition.should eq("SELECT vw_users.name FROM vw_users")

        error = expect_raises(ArgumentError) do
          schema.create_view :vw_active, schema.query.from(:vw_users).select(:name).where(active: true)
        end
        error.message.to_s.should contain("binds 1 value")
        error.message.to_s.should contain("write the view's query as a String")
        schema.database.view?(:vw_active).should be_false
      end
    end
  end

  describe "inverses" do
    it "undoes create with drop, and drop with create when it was given the query" do
      create = Expression::CreateView.new("vw_totals", "SELECT 1", materialized: true, with_data: false)
      drop = create.inverse.as(Expression::DropView)
      {drop.name, drop.materialized?, drop.query}.should eq({"vw_totals", true, "SELECT 1"})

      again = drop.inverse.as(Expression::CreateView)
      {again.name, again.query, again.materialized?, again.with_data?}.should eq({"vw_totals", "SELECT 1", true, false})
    end

    it "names the argument a drop without its query lacks" do
      expect_raises(CQL::IrreversibleMigration, /drop_view :vw_names cannot be reversed: give it the view's query/) do
        Expression::DropView.new("vw_names").inverse
      end
      expect_raises(CQL::IrreversibleMigration, /drop_materialized_view :vw_totals cannot be reversed/) do
        Expression::DropView.new("vw_totals", materialized: true).inverse
      end
    end

    it "does not reverse a replacement, whose earlier definition it never saw" do
      expect_raises(CQL::IrreversibleMigration, /create_view :vw_names, or_replace: true cannot be reversed/) do
        Expression::CreateView.new("vw_names", "SELECT 1", or_replace: true).inverse
      end
    end

    it "has nothing to undo for a refresh" do
      Expression::RefreshMaterializedView.new("vw_totals").inverse.should be_nil
    end
  end

  describe "on a live SQLite" do
    it "creates the view going up and drops it going down" do
      with_views_sqlite(:vw_migration) do |schema|
        with_view_migrations(schema, [ViewsSpecCreate.as(CQL::BaseMigration.class)]) do |migrator|
          migrator.up
          schema.database.view?(:vw_active_users).should be_true
          schema.database.tables.should eq(["vw_migrations", "vw_users"])
          schema.exec("INSERT INTO vw_users (name, active) VALUES ('ann', 1), ('bob', 0)")
          schema.with_connection(&.query_all("SELECT name FROM vw_active_users", as: String)).should eq(["ann"])

          migrator.down
          schema.database.view?(:vw_active_users).should be_false
          schema.database.table?(:vw_users).should be_false
        end
      end
    end

    it "recreates a dropped view going down when the drop names its query" do
      with_views_sqlite(:vw_drop) do |schema|
        migrations = [ViewsSpecCreate.as(CQL::BaseMigration.class), ViewsSpecDrop.as(CQL::BaseMigration.class)]
        with_view_migrations(schema, migrations) do |migrator|
          migrator.up
          schema.database.views.should be_empty
          migrator.rollback(1)
          view = schema.database.view(:vw_active_users)
          {view.name, view.definition, view.materialized?}.should eq({"vw_active_users", ACTIVE, false})
        end
      end
    end

    it "runs nothing going down when one change cannot be reversed" do
      with_views_sqlite(:vw_irreversible) do |schema|
        migrations = [ViewsSpecCreate.as(CQL::BaseMigration.class), ViewsSpecDropWithoutQuery.as(CQL::BaseMigration.class)]
        with_view_migrations(schema, migrations) do |migrator|
          migrator.up
          schema.database.views.map(&.name).should eq(["vw_names"])
          expect_raises(CQL::IrreversibleMigration, /drop_view :vw_active_users cannot be reversed/) { migrator.rollback(1) }
          schema.database.views.map(&.name).should eq(["vw_names"])
          migrator.applied_migrations.map(&.version).sort!.should eq([1_i64, 3_i64])
        end
      end
    end

    it "applies nothing of a migration that creates a materialized view" do
      with_views_sqlite(:vw_materialized_migration) do |schema|
        migrations = [ViewsSpecCreate.as(CQL::BaseMigration.class), ViewsSpecMaterialized.as(CQL::BaseMigration.class)]
        with_view_migrations(schema, migrations) do |migrator|
          expect_raises(Exception, /SQLite does not support materialized views/) { migrator.up }
          schema.database.views.should be_empty
          schema.database.table?(:vw_users).should be_false
          migrator.applied_migrations.should be_empty
        end
      end
    end

    it "reads the query of a view SQLite keeps as it was written" do
      {
        %(CREATE VIEW v AS SELECT 1)                                     => "SELECT 1",
        %(CREATE VIEW "as" AS SELECT 2)                                  => "SELECT 2",
        %(CREATE TEMP VIEW IF NOT EXISTS main.[sales as of] AS SELECT 3) => "SELECT 3",
        %(create view v (id, "as") as\n  select a as b from t)           => "select a as b from t",
        %(CREATE VIEW `v``w`(x)AS SELECT 4)                              => "SELECT 4",
        %(something else)                                                => "something else",
      }.each { |statement, query| CQL::SchemaDump::SqliteInspector.view_query(statement).should eq(query) }
    end

    it "refuses a materialized view before anything runs" do
      with_views_sqlite(:vw_materialized_sqlite) do |schema|
        expect_raises(CQL::SQLiteUnsupportedFeatureError, /materialized views/) do
          schema.create_materialized_view :vw_totals, "SELECT 1"
        end
        schema.database.views.should be_empty
      end
    end

    it "reads views apart from tables, and says which one is missing" do
      with_views_sqlite(:vw_read) do |schema|
        schema.exec("CREATE TABLE vw_users (id INTEGER PRIMARY KEY, name TEXT)")
        schema.exec(%(CREATE VIEW IF NOT EXISTS "vw_b" (label) AS\n  SELECT name FROM vw_users))
        schema.create_view :vw_a, "SELECT id FROM vw_users;"

        schema.database.views.map { |view| {view.name, view.definition} }.should eq([
          {"vw_a", "SELECT id FROM vw_users"}, {"vw_b", "SELECT name FROM vw_users"},
        ])
        schema.database.tables.should eq(["vw_users"])
        schema.database.view?("vw_b").should be_true
        schema.database.view?(:vw_users).should be_false
        error = expect_raises(CQL::Database::ViewNotFound) { schema.database.view(:vw_c) }
        error.message.should eq(%(The database has no view "vw_c"; it has vw_a, vw_b))

        schema.drop_view :vw_a
        schema.database.views.map(&.name).should eq(["vw_b"])
      end
    end

    it "leaves a note for each view in the schema dump, which declares tables only" do
      with_views_sqlite(:vw_dump) do |schema|
        schema.exec("CREATE TABLE vw_users (id INTEGER PRIMARY KEY, name TEXT)")
        schema.create_view :vw_names, "SELECT name FROM vw_users"
        content = CQL::SchemaDump.new(schema).generate_schema_content(:AppSchema, :app_schema)
        content.should contain(%(  # The view "vw_names" is not declared here: a schema file declares tables. ) +
                               "A migration creates it (create_view), and structure_dump carries its definition.\n")
        content.should_not contain("table :vw_names")
      end
    end
  end

  describe "on MySQL" do
    it "reads tables and views apart" do
      # No MySQL server runs here: the statements are held to their text, the rows to their mapping.
      CQL::SchemaDump::MysqlInspector::TABLE_NAMES_SQL.should contain("TABLE_TYPE <> 'VIEW'")
      CQL::SchemaDump::MysqlInspector::VIEWS_SQL.should contain("INFORMATION_SCHEMA.VIEWS")
      rows = [{"vw_a", "select 1"}, {"vw_hidden", nil}] of {String, String?}
      CQL::SchemaDump::MysqlInspector.view_infos(rows).map { |view| {view.name, view.definition, view.materialized?} }.should eq([
        {"vw_a", "select 1", false}, {"vw_hidden", "", false},
      ])
    end
  end

  describe "on a live PostgreSQL" do
    it "creates, refreshes, reads back and reverses views and materialized views" do
      require_postgres!
      schema = CQL::Schema.new(:vw_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP MATERIALIZED VIEW IF EXISTS vw_totals")
        schema.exec("DROP VIEW IF EXISTS vw_active_users")
        schema.exec("DROP TABLE IF EXISTS vw_users")
        schema.exec("DROP TABLE IF EXISTS vw_migrations")
        migrations = [ViewsSpecCreate.as(CQL::BaseMigration.class), ViewsSpecMaterialized.as(CQL::BaseMigration.class)]
        with_view_migrations(schema, migrations) do |migrator|
          migrator.up
          CQL::SchemaDump.new(schema).generate_schema_content(:AppSchema, :app_schema).should contain(
            %(  # The materialized view "vw_totals" is not declared here: a schema file declares tables. ) +
            "A migration creates it (create_materialized_view), and structure_dump carries its definition.\n")
          schema.database.views.map { |view| {view.name, view.materialized?} }.should eq([
            {"vw_active_users", false}, {"vw_totals", true},
          ])
          schema.database.view(:vw_active_users).definition.should contain("FROM vw_users")
          schema.database.view(:vw_active_users).definition.should_not end_with(";")
          schema.database.tables.should_not contain("vw_totals")
          schema.with_connection(&.query_all("SELECT total FROM vw_totals", as: Int64)).should eq([0_i64])

          schema.create_view :vw_active_users, "SELECT id, name FROM vw_users WHERE NOT active", or_replace: true
          schema.database.view(:vw_active_users).definition.should contain("NOT")
          schema.exec("CREATE UNIQUE INDEX vw_totals_total ON vw_totals (total)")
          schema.refresh_materialized_view :vw_totals, concurrently: true

          migrator.rollback(1)
          schema.database.views.map(&.name).should eq(["vw_active_users"])
          migrator.rollback(1)
          schema.database.views.should be_empty
          schema.database.table?(:vw_users).should be_false
        end

        all = migrations + [ViewsSpecDropMaterialized.as(CQL::BaseMigration.class), ViewsSpecReplace.as(CQL::BaseMigration.class)]
        with_view_migrations(schema, all) do |migrator|
          migrator.up
          schema.database.views.map(&.name).should eq(["vw_active_users"])
          replaced = schema.database.view(:vw_active_users).definition

          expect_raises(CQL::IrreversibleMigration, /create_view :vw_active_users, or_replace: true cannot be reversed/) do
            migrator.rollback(1)
          end
          schema.database.view(:vw_active_users).definition.should eq(replaced)
          migrator.applied_migrations.map(&.version).sort!.should eq([1_i64, 4_i64, 5_i64, 6_i64])

          schema.exec("DELETE FROM vw_migrations WHERE version = 6")
          migrator.rollback(1)
          schema.database.view(:vw_totals).materialized?.should be_true
          populated = schema.with_connection(&.query_all("SELECT relispopulated FROM pg_class WHERE oid = 'vw_totals'::regclass", as: Bool))
          populated.should eq([false])
        end
      ensure
        begin
          schema.exec("DROP MATERIALIZED VIEW IF EXISTS vw_totals")
          schema.exec("DROP VIEW IF EXISTS vw_active_users")
          schema.exec("DROP TABLE IF EXISTS vw_users")
          schema.exec("DROP TABLE IF EXISTS vw_migrations")
        ensure
          schema.close
        end
      end
    end
  end
end
