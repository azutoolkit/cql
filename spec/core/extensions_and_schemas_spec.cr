require "../spec_helper"

abstract class ExtensionsSpecMigration < CQL::BaseMigration
end

class ExtensionsSpecEnable < ExtensionsSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    enable_extension "citext"
    enable_extension "uuid-ossp"
    create_schema :exs_audit
    create_enum "exs_audit.exs_level", %w[low high]
  end
end

class ExtensionsSpecDisable < ExtensionsSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    disable_extension "citext"
    drop_enum "exs_audit.exs_level", %w[low high]
    drop_schema :exs_audit
  end
end

private def object_sql(adapter : CQL::Adapter, node : Expression::Node, quote : Bool = false) : String
  node.accept(Expression::Generator.new(adapter, quote))
end

private def with_extension_migrations(schema : CQL::Schema, migrations : Array(CQL::BaseMigration.class), &)
  original = CQL::Migrator.migrations
  begin
    CQL::Migrator.migrations = migrations
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :exs_migrations, auto_sync: false))
  ensure
    CQL::Migrator.migrations = original
  end
end

private def drop_extension_objects(schema : CQL::Schema) : Nil
  schema.exec("DROP TABLE IF EXISTS exs_migrations")
  schema.exec("DROP SCHEMA IF EXISTS exs_audit CASCADE")
  schema.exec("DROP SCHEMA IF EXISTS pgx_exs CASCADE")
  schema.exec(%(DROP EXTENSION IF EXISTS "uuid-ossp"))
  schema.exec("DROP EXTENSION IF EXISTS citext")
end

describe "extensions and schemas" do
  describe "generated SQL" do
    it "enables and disables an extension on PostgreSQL, its name always quoted" do
      object_sql(CQL::Adapter::Postgres, Expression::EnableExtension.new("pgcrypto"))
        .should eq(%(CREATE EXTENSION IF NOT EXISTS "pgcrypto"))
      object_sql(CQL::Adapter::Postgres, Expression::EnableExtension.new("uuid-ossp"))
        .should eq(%(CREATE EXTENSION IF NOT EXISTS "uuid-ossp"))
      object_sql(CQL::Adapter::Postgres, Expression::DisableExtension.new("uuid-ossp"))
        .should eq(%(DROP EXTENSION IF EXISTS "uuid-ossp"))
    end

    it "refuses an extension name that is more than a name" do
      [%(x"; DROP TABLE users; --), "", "1st", "pg crypto", "a" * 64].each do |name|
        expect_raises(ArgumentError, /Invalid extension name/) { Expression::EnableExtension.new(name) }
        expect_raises(ArgumentError, /Invalid extension name/) { Expression::DisableExtension.new(name) }
      end
    end

    it "refuses extensions on CockroachDB, MySQL and SQLite" do
      expect_raises(CQL::DialectError, /CockroachDB.*extensions/) do
        object_sql(CQL::Adapter::CockroachDB, Expression::EnableExtension.new("pgcrypto"))
      end
      expect_raises(CQL::DialectError, /CockroachDB.*extensions/) do
        object_sql(CQL::Adapter::CockroachDB, Expression::DisableExtension.new("pgcrypto"))
      end
      expect_raises(CQL::MySqlUnsupportedFeatureError, /extensions/) do
        object_sql(CQL::Adapter::MySql, Expression::EnableExtension.new("pgcrypto"))
      end
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /extensions/) do
        object_sql(CQL::Adapter::SQLite, Expression::DisableExtension.new("pgcrypto"))
      end
    end

    it "creates and drops a schema on PostgreSQL and CockroachDB" do
      {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB}.each do |adapter|
        object_sql(adapter, Expression::CreateNamespace.new("audit")).should eq("CREATE SCHEMA audit")
        object_sql(adapter, Expression::DropNamespace.new("audit")).should eq("DROP SCHEMA audit")
        object_sql(adapter, Expression::CreateNamespace.new("audit"), quote: true).should eq(%(CREATE SCHEMA "audit"))
      end
    end

    it "refuses a schema name that is not one identifier" do
      [%(a"; DROP TABLE users; --), "audit.inner", "", "1st"].each do |name|
        expect_raises(ArgumentError, /Invalid schema name/) { object_sql(CQL::Adapter::Postgres, Expression::CreateNamespace.new(name)) }
        expect_raises(ArgumentError, /Invalid schema name/) { object_sql(CQL::Adapter::Postgres, Expression::DropNamespace.new(name), quote: true) }
      end
    end

    it "refuses schemas on MySQL and SQLite" do
      expect_raises(CQL::MySqlUnsupportedFeatureError, /schemas \(namespaces\)/) do
        object_sql(CQL::Adapter::MySql, Expression::CreateNamespace.new("audit"))
      end
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /schemas \(namespaces\)/) do
        object_sql(CQL::Adapter::SQLite, Expression::DropNamespace.new("audit"))
      end
    end
  end

  describe "inverses" do
    it "pairs enable with disable, and create with drop" do
      Expression::EnableExtension.new("citext").inverse.as(Expression::DisableExtension).name.should eq("citext")
      Expression::DisableExtension.new("citext").inverse.as(Expression::EnableExtension).name.should eq("citext")
      Expression::CreateNamespace.new("audit").inverse.as(Expression::DropNamespace).name.should eq("audit")
      Expression::DropNamespace.new("audit").inverse.as(Expression::CreateNamespace).name.should eq("audit")
    end
  end

  describe "on SQLite" do
    it "reads none of either and refuses both before anything runs" do
      schema = CQL::Schema.new(:exs_sqlite, "sqlite3://%3Amemory%3A?initial_pool_size=0", CQL::Adapter::SQLite)
      begin
        schema.database.extensions.should be_empty
        schema.database.schemas.should be_empty
        schema.database.extension?(:citext).should be_false
        schema.database.schema?(:audit).should be_false
        expect_raises(CQL::SQLiteUnsupportedFeatureError) { schema.enable_extension "citext" }
        expect_raises(CQL::SQLiteUnsupportedFeatureError) { schema.create_schema :audit }
      ensure
        schema.close
      end
    end
  end

  describe "on a live PostgreSQL" do
    it "enables extensions and creates a schema going up, and takes them away going down" do
      require_postgres!
      schema = CQL::Schema.new(:exs_live, postgres_database_url, CQL::Adapter::Postgres)
      begin
        drop_extension_objects(schema)
        with_extension_migrations(schema, [ExtensionsSpecEnable.as(CQL::BaseMigration.class)]) do |migrator|
          migrator.up
          schema.database.extension?("citext").should be_true
          schema.database.extension?("uuid-ossp").should be_true
          schema.database.extensions.should eq(schema.database.extensions.sort)
          schema.database.schema?(:exs_audit).should be_true
          schema.database.schemas.should contain("public")
          schema.database.schemas.any?(&.starts_with?("pg_")).should be_false
          schema.database.schemas.should_not contain("information_schema")

          # Enabling again changes nothing.
          schema.enable_extension :citext

          content = CQL::SchemaDump.new(schema).generate_schema_content(:AppSchema, :app_schema)
          content.should contain(%(  # The extension "citext" is not enabled here: a schema file declares tables. ) +
                                 "A migration enables it (enable_extension).\n")
          content.should contain(%(# The extension "uuid-ossp" is not enabled here))
          content.should_not contain("plpgsql")

          migrator.down
          schema.database.extension?("citext").should be_false
          schema.database.extension?("uuid-ossp").should be_false
          schema.database.schema?(:exs_audit).should be_false
        end
      ensure
        begin
          drop_extension_objects(schema)
        ensure
          schema.close
        end
      end
    end

    it "puts a disabled extension and a dropped schema back going down" do
      require_postgres!
      schema = CQL::Schema.new(:exs_live_back, postgres_database_url, CQL::Adapter::Postgres)
      begin
        drop_extension_objects(schema)
        migrations = [ExtensionsSpecEnable.as(CQL::BaseMigration.class), ExtensionsSpecDisable.as(CQL::BaseMigration.class)]
        with_extension_migrations(schema, migrations) do |migrator|
          migrator.up
          schema.database.extension?("citext").should be_false
          schema.database.schema?(:exs_audit).should be_false

          migrator.rollback(1)
          schema.database.extension?("citext").should be_true
          schema.database.schema?(:exs_audit).should be_true
          schema.exec_query do |connection|
            connection.scalar("SELECT count(*) FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace " \
                              "WHERE n.nspname = 'exs_audit' AND t.typname = 'exs_level'").should eq(1_i64)
          end
        end
      ensure
        begin
          drop_extension_objects(schema)
        ensure
          schema.close
        end
      end
    end

    it "leaves a schema that holds something where it is" do
      require_postgres!
      schema = CQL::Schema.new(:exs_live_full, postgres_database_url, CQL::Adapter::Postgres)
      begin
        drop_extension_objects(schema)
        schema.create_schema :exs_audit
        schema.create_enum "exs_audit.exs_level", %w[low high]
        expect_raises(Exception, /exs_audit/) { schema.drop_schema :exs_audit }
        schema.database.schema?(:exs_audit).should be_true

        # Only the system's `pg_` namespaces are left out: the underscore is not a wildcard.
        schema.create_schema :pgx_exs
        schema.database.schema?(:pgx_exs).should be_true
      ensure
        begin
          drop_extension_objects(schema)
        ensure
          schema.close
        end
      end
    end
  end
end
