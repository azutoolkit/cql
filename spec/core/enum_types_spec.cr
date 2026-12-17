require "../spec_helper"

abstract class EnumTypesSpecMigration < CQL::BaseMigration
end

class EnumTypesSpecCreate < EnumTypesSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_enum :ent_mood, %w[sad ok happy]
    create_table :ent_people do
      primary :id, Int64
      enum_column :mood, type: :ent_mood, default: "ok"
    end
    add_column :ent_people, :was, String, enum_type: :ent_mood
    rename_enum_value :ent_mood, from: "ok", to: "fine"
  end
end

class EnumTypesSpecAddValue < EnumTypesSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    add_enum_value :ent_mood, "great", after: "happy"
  end
end

class EnumTypesSpecDrop < EnumTypesSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    remove_column :ent_people, :was, String, enum_type: :ent_mood
    drop_enum :ent_size, %w[small large]
  end
end

private def enum_sql(adapter : CQL::Adapter, node : Expression::Node, quote : Bool = false) : String
  node.accept(Expression::Generator.new(adapter, quote))
end

private def enum_schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
  case adapter
  in .sq_lite?
    CQL::Schema.new(name, "sqlite3://%3Amemory%3A?initial_pool_size=0", adapter)
  in .my_sql?
    CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter,
      source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
  in .postgres?, .cockroach_db?
    CQL::Schema.new(name, "postgres://localhost:1/none?initial_pool_size=0", adapter)
  end
end

private def with_enum_migrations(schema : CQL::Schema, migrations : Array(CQL::BaseMigration.class), &)
  original = CQL::Migrator.migrations
  begin
    CQL::Migrator.migrations = migrations
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :ent_migrations, auto_sync: false))
  ensure
    CQL::Migrator.migrations = original
  end
end

private def drop_enum_objects(schema : CQL::Schema) : Nil
  schema.exec("DROP TABLE IF EXISTS ent_people")
  schema.exec("DROP TABLE IF EXISTS ent_migrations")
  schema.exec("DROP TYPE IF EXISTS ent_mood")
  schema.exec("DROP TYPE IF EXISTS ent_size")
end

private POSTGRES_LIKE = {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB}

describe "enum types" do
  describe "generated SQL" do
    it "creates, extends, renames in and drops a type on PostgreSQL and CockroachDB" do
      POSTGRES_LIKE.each do |adapter|
        enum_sql(adapter, Expression::CreateEnum.new("mood", ["sad", "it's ok"])).should eq(
          "CREATE TYPE mood AS ENUM ('sad', 'it''s ok')")
        enum_sql(adapter, Expression::CreateEnum.new("mood", [] of String)).should eq("CREATE TYPE mood AS ENUM ()")
        enum_sql(adapter, Expression::AddEnumValue.new("mood", "great")).should eq("ALTER TYPE mood ADD VALUE 'great'")
        enum_sql(adapter, Expression::AddEnumValue.new("mood", "great", before: "it's ok")).should eq(
          "ALTER TYPE mood ADD VALUE 'great' BEFORE 'it''s ok'")
        enum_sql(adapter, Expression::AddEnumValue.new("mood", "great", after: "sad")).should eq(
          "ALTER TYPE mood ADD VALUE 'great' AFTER 'sad'")
        enum_sql(adapter, Expression::RenameEnumValue.new("mood", "sad", "blue")).should eq(
          "ALTER TYPE mood RENAME VALUE 'sad' TO 'blue'")
        enum_sql(adapter, Expression::DropEnum.new("mood")).should eq("DROP TYPE mood")
      end
    end

    it "quotes the name, and each part of a qualified one, when the schema quotes identifiers" do
      enum_sql(CQL::Adapter::Postgres, Expression::CreateEnum.new("audit.mood", ["ok"]), quote: true).should eq(
        %(CREATE TYPE "audit"."mood" AS ENUM ('ok')))
    end

    it "refuses a name that is not an identifier, quoting or not" do
      hostile = "mood AS ENUM (); DROP TABLE users; --"
      nodes = [
        Expression::CreateEnum.new(hostile, ["ok"]), Expression::DropEnum.new(hostile),
        Expression::AddEnumValue.new(hostile, "x"), Expression::RenameEnumValue.new(hostile, "a", "b"),
      ] of Expression::Node
      nodes.each do |node|
        [false, true].each do |quote|
          expect_raises(ArgumentError, /Invalid enum type name/) { enum_sql(CQL::Adapter::Postgres, node, quote: quote) }
        end
      end
    end

    it "refuses enum types on MySQL and SQLite, naming enum_column" do
      nodes = [
        Expression::CreateEnum.new("mood", ["ok"]), Expression::DropEnum.new("mood"),
        Expression::AddEnumValue.new("mood", "x"), Expression::RenameEnumValue.new("mood", "a", "b"),
      ] of Expression::Node
      nodes.each do |node|
        error = expect_raises(CQL::MySqlUnsupportedFeatureError, /enum types/) { enum_sql(CQL::Adapter::MySql, node) }
        error.message.to_s.should contain("enum_column :name, values: [...]")
        expect_raises(CQL::SQLiteUnsupportedFeatureError, /enum types/) { enum_sql(CQL::Adapter::SQLite, node) }
      end
    end

    it "writes a quote and a backslash in a value as an escaped literal" do
      enum_sql(CQL::Adapter::Postgres, Expression::CreateEnum.new("ent_mood", ["it's", "a\\b"]))
        .should eq("CREATE TYPE ent_mood AS ENUM ('it''s', E'a\\\\b')")
    end

    it "refuses an empty value" do
      expect_raises(ArgumentError, "create_enum :ent_mood holds an empty value, which PostgreSQL refuses") do
        Expression::CreateEnum.new("ent_mood", ["sad", ""])
      end
    end

    it "refuses a value listed twice, and a place given twice" do
      expect_raises(ArgumentError, /create_enum :mood holds "ok" twice/) { Expression::CreateEnum.new("mood", %w[ok sad ok]) }
      expect_raises(ArgumentError, /takes before: or after:, not both/) do
        Expression::AddEnumValue.new("mood", "x", before: "a", after: "b")
      end
    end
  end

  describe "inverses" do
    it "undoes create with drop, and drop with create when it was given the values" do
      drop = Expression::CreateEnum.new("mood", %w[sad ok]).inverse.as(Expression::DropEnum)
      {drop.name, drop.values}.should eq({"mood", %w[sad ok]})
      create = drop.inverse.as(Expression::CreateEnum)
      {create.name, create.values}.should eq({"mood", %w[sad ok]})
    end

    it "names the argument a drop without its values lacks" do
      expect_raises(CQL::IrreversibleMigration, /drop_enum :mood cannot be reversed: give it the type's values/) do
        Expression::DropEnum.new("mood").inverse
      end
    end

    it "renames a value back" do
      back = Expression::RenameEnumValue.new("mood", "ok", "fine").inverse.as(Expression::RenameEnumValue)
      {back.name, back.from, back.to}.should eq({"mood", "fine", "ok"})
    end

    it "cannot take an added value out again" do
      expect_raises(CQL::IrreversibleMigration, /add_enum_value :mood, "great" cannot be reversed: a value cannot be taken out/) do
        Expression::AddEnumValue.new("mood", "great").inverse
      end
    end
  end

  describe "a column of an enum type" do
    it "is written with the type's name, in a table and in an added column" do
      POSTGRES_LIKE.each do |adapter|
        schema = enum_schema(adapter, adapter.postgres? ? :ent_col_pg : :ent_col_crdb)
        schema.table :ent_people do
          primary :id, Int64
          enum_column :mood, type: :ent_mood, default: "ok"
          enum_column :other, type: "audit.ent_mood", null: true
          enum_column :past, type: :ent_mood, array: true
        end
        schema.ent_people.create_sql.should eq(
          "CREATE TABLE IF NOT EXISTS ent_people (id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " \
          "mood ent_mood DEFAULT 'ok' NOT NULL, other audit.ent_mood, past ent_mood[] NOT NULL)")

        alter_table = CQL::AlterTable.new(schema.tables[:ent_people], schema)
        alter_table.add_column :was, String, enum_type: :ent_mood
        alter_table.to_sql(schema.new_generator).should eq("ALTER TABLE ent_people ADD COLUMN was ent_mood;\n")
        alter_table.inverse_statements(schema.new_generator).should eq(["ALTER TABLE ent_people DROP COLUMN was"])

        removal = CQL::AlterTable.new(schema.tables[:ent_people], schema)
        removal.remove_column :was, String, enum_type: :ent_mood
        removal.inverse_statements(schema.new_generator).should eq(["ALTER TABLE ent_people ADD COLUMN was ent_mood"])
      end
    end

    it "quotes the type's name with the schema's identifiers" do
      schema = CQL::Schema.new(:ent_quoted, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres,
        quote_identifiers: true)
      schema.table :ent_people do
        enum_column :mood, type: "audit.ent_mood"
      end
      schema.ent_people.create_sql.should eq(
        %(CREATE TABLE IF NOT EXISTS "ent_people" ("mood" "audit"."ent_mood" NOT NULL)))
    end

    it "keeps the type through a copied declaration" do
      schema = enum_schema(CQL::Adapter::Postgres, :ent_copy)
      schema.table :ent_people do
        enum_column :mood, type: :ent_mood
      end
      copy = schema.tables[:ent_people].copy_declaration(schema)
      copy.create_sql.should contain("mood ent_mood NOT NULL")
    end

    it "takes values: or type:, one of them, and a type that is an identifier" do
      schema = enum_schema(CQL::Adapter::Postgres, :ent_args)
      table = schema.table(:ent_people) { primary :id, Int64 }
      expect_raises(ArgumentError, /enum_column mood takes values: .* or type: .*, one of them/) { table.enum_column :mood }
      expect_raises(ArgumentError, /one of them/) { table.enum_column :mood, values: %w[a], type: :ent_mood }
      expect_raises(ArgumentError, /Invalid enum type name/) { table.enum_column :mood, type: "mood; DROP TABLE x" }
      table.columns.has_key?(:mood).should be_false
      expect_raises(ArgumentError, "enum_column mood: check_name: names the check of values:, and type: writes none") do
        table.enum_column :mood, type: :ent_mood, check_name: :chk_mood
      end
      expect_raises(ArgumentError, "enum_column mood: array: needs type:, an array of an enum type") do
        table.enum_column :mood, values: %w[a], array: true
      end
    end

    it "is a String column: enum_type: on another type is refused" do
      schema = enum_schema(CQL::Adapter::Postgres, :ent_refused)
      schema.table(:ent_people) { primary :id, Int64 }
      alter_table = CQL::AlterTable.new(schema.tables[:ent_people], schema)
      expect_raises(ArgumentError, "enum_type: applies to a String column, and level is Int32") do
        alter_table.add_column :level, Int32, enum_type: :ent_mood
      end
      expect_raises(ArgumentError, "enum_type: applies to a String column, and price is a decimal") do
        alter_table.add_column :price, CQL::Decimal, enum_type: :ent_mood
      end
      refusal = "size:, sql_type:, collation:, precision: and zone: do not apply to mood, a column of the enum type ent_mood"
      expect_raises(ArgumentError, refusal) { alter_table.add_column :mood, String, size: 10, enum_type: :ent_mood }
      expect_raises(ArgumentError, refusal) { alter_table.add_column :mood, String, collation: "C", enum_type: :ent_mood }
      expect_raises(ArgumentError, refusal) { alter_table.remove_column :mood, String, precision: 3, enum_type: :ent_mood }
    end

    it "is refused on MySQL and SQLite when the table is written" do
      {CQL::Adapter::MySql => CQL::MySqlUnsupportedFeatureError, CQL::Adapter::SQLite => CQL::SQLiteUnsupportedFeatureError}.each do |adapter, error|
        schema = enum_schema(adapter, adapter.my_sql? ? :ent_mysql : :ent_sqlite)
        schema.table :ent_people do
          enum_column :mood, type: :ent_mood
        end
        expect_raises(error, /enum types/) { schema.ent_people.create_sql }
      end
    end
  end

  describe "the default PostgreSQL reports for a column of an enum type" do
    it "is reduced to its label, and left alone when it is not a quoted literal" do
      reduced = ->(reported : String?) { CQL::SchemaDump::PostgresInspector.enum_default(reported) }
      reduced.call("'fine'::mood").should eq("fine")
      reduced.call("'it''s'::mood").should eq("it's")
      reduced.call("'a''::b'::mood").should eq("a'::b")
      reduced.call("'{sad,ok}'::mood[]").should eq("{sad,ok}")
      reduced.call("ARRAY['sad'::mood]").should eq("ARRAY['sad'::mood]")
      reduced.call(nil).should be_nil
    end
  end

  describe "on SQLite" do
    it "reads no enum types and refuses to create one before anything runs" do
      schema = CQL::Schema.new(:ent_live_sqlite, "sqlite3://%3Amemory%3A?initial_pool_size=0", CQL::Adapter::SQLite)
      begin
        schema.database.enums.should be_empty
        schema.database.enum?(:mood).should be_false
        expect_raises(CQL::SQLiteUnsupportedFeatureError, /enum types/) { schema.create_enum :mood, %w[ok] }
      ensure
        schema.close
      end
    end
  end

  describe "on a live PostgreSQL" do
    it "creates the types, uses them in columns, reads them back and reverses the changes" do
      require_postgres!
      schema = CQL::Schema.new(:ent_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        drop_enum_objects(schema)
        migrations = [EnumTypesSpecCreate.as(CQL::BaseMigration.class)]
        with_enum_migrations(schema, migrations) do |migrator|
          migrator.up
          schema.database.enums.map { |type| {type.name, type.values} }.should eq([{"ent_mood", %w[sad fine happy]}])
          schema.database.enum?(:ent_mood).should be_true
          schema.database.columns(:ent_people).map { |column| {column.name, column.type, column.enum_type, column.null?} }.should eq([
            {"id", "Int64", nil, false}, {"mood", "String", "ent_mood", false}, {"was", "String", "ent_mood", true},
          ])

          schema.exec("INSERT INTO ent_people (was) VALUES ('sad')")
          schema.insert.into(:ent_people).values(mood: "happy", was: "fine").commit
          rows = schema.query.from(:ent_people).select(:mood, :was).where(mood: "happy").all({String, String?})
          rows.should eq([{"happy", "fine"}])
          expect_raises(Exception, /ent_mood/) { schema.exec("INSERT INTO ent_people (mood) VALUES ('angry')") }

          # The same through CQL's own PostgreSQL engine.
          engine = CQL::Schema.new(:ent_live_engine, postgres_database_url, CQL::Adapter::Postgres,
            source: CQL::Postgres::EngineSource.new(
              CQL::Postgres::AsyncEngine.new(CQL::Postgres::Pool.new(CQL::Postgres::Config.parse(postgres_database_url)), CQL::Adapter::Postgres)))
          begin
            engine.table :ent_people do
              primary :id, Int64
              enum_column :mood, type: :ent_mood, default: "fine"
              enum_column :was, type: :ent_mood, null: true
            end
            engine.insert.into(:ent_people).values(mood: "sad", was: "happy").commit
            engine.query.from(:ent_people).select(:mood, :was).where(mood: "sad").all({String, String?}).should eq([{"sad", "happy"}])
          ensure
            engine.close
          end

          content = CQL::SchemaDump.new(schema).generate_schema_content(:AppSchema, :app_schema)
          content.should contain(%(    enum_column :mood, type: :ent_mood, default: "fine"\n))
          content.should contain("    enum_column :was, type: :ent_mood, null: true\n")
          content.should contain(%(  # The enum type "ent_mood" ("sad", "fine", "happy") is not declared here: a schema file ) +
                                 "declares tables. A migration creates it (create_enum) before a table that uses it.\n")

          schema.exec("DELETE FROM ent_people")
          migrator.down
          schema.database.enums.should be_empty
          schema.database.table?(:ent_people).should be_false
        end
      ensure
        begin
          drop_enum_objects(schema)
        ensure
          schema.close
        end
      end
    end

    it "adds a value where asked, and says that it cannot take it out" do
      require_postgres!
      schema = CQL::Schema.new(:ent_live_add, postgres_database_url, CQL::Adapter::Postgres)
      begin
        drop_enum_objects(schema)
        migrations = [EnumTypesSpecCreate.as(CQL::BaseMigration.class), EnumTypesSpecAddValue.as(CQL::BaseMigration.class)]
        with_enum_migrations(schema, migrations) do |migrator|
          migrator.up
          schema.add_enum_value :ent_mood, "numb", before: "sad"
          schema.database.enums.first.values.should eq(%w[numb sad fine happy great])

          expect_raises(CQL::IrreversibleMigration, /add_enum_value :ent_mood, "great" cannot be reversed/) { migrator.rollback(1) }
          schema.database.enums.first.values.should eq(%w[numb sad fine happy great])
          migrator.applied_migrations.map(&.version).sort!.should eq([1_i64, 2_i64])
        end
      ensure
        begin
          drop_enum_objects(schema)
        ensure
          schema.close
        end
      end
    end

    it "reads an array of an enum type, and a type of another namespace, and dumps both as declared" do
      require_postgres!
      schema = CQL::Schema.new(:ent_live_shapes, postgres_database_url, CQL::Adapter::Postgres)
      begin
        drop_enum_objects(schema)
        schema.exec("DROP SCHEMA IF EXISTS ent_ns CASCADE")
        schema.exec("CREATE SCHEMA ent_ns")
        schema.create_enum :ent_mood, %w[sad happy]
        schema.create_enum "ent_ns.ent_level", %w[low high]
        schema.table :ent_people do
          primary :id, Int64
          enum_column :past, type: :ent_mood, array: true
          enum_column :level, type: "ent_ns.ent_level", default: "low"
          text :name
        end
        schema.ent_people.create!

        columns = schema.database.columns(:ent_people).to_h { |column| {column.name, column} }
        columns["past"].enum_type.should eq("ent_mood")
        columns["past"].array?.should be_true
        columns["level"].enum_type.should eq("ent_ns.ent_level")
        columns["level"].default.should eq("low")
        columns["name"].enum_type.should be_nil
        schema.database.enums.map(&.name).should eq(["ent_mood"])

        content = CQL::SchemaDump.new(schema).generate_schema_content(:AppSchema, :app_schema)
        content.should contain("    enum_column :past, type: :ent_mood, array: true\n")
        content.should contain(%(    enum_column :level, type: "ent_ns.ent_level", default: "low"\n))
      ensure
        begin
          schema.exec("DROP TABLE IF EXISTS ent_people")
          schema.exec("DROP SCHEMA IF EXISTS ent_ns CASCADE")
          drop_enum_objects(schema)
        ensure
          schema.close
        end
      end
    end

    it "keeps a value with a line break inside the dump's comment" do
      require_postgres!
      schema = CQL::Schema.new(:ent_live_dump, postgres_database_url, CQL::Adapter::Postgres)
      begin
        drop_enum_objects(schema)
        schema.create_enum :ent_size, ["small", "large\nputs \"ran\""]
        content = CQL::SchemaDump.new(schema).generate_schema_content(:AppSchema, :app_schema)
        content.should contain(%q(# The enum type "ent_size" ("small", "large\nputs \"ran\"") is not declared here))
        content.lines.count(&.includes?("puts")).should eq(1)
      ensure
        begin
          drop_enum_objects(schema)
        ensure
          schema.close
        end
      end
    end

    it "creates a dropped type again going down, and puts a removed column back" do
      require_postgres!
      schema = CQL::Schema.new(:ent_live_drop, postgres_database_url, CQL::Adapter::Postgres)
      begin
        drop_enum_objects(schema)
        schema.create_enum :ent_size, %w[small large]
        migrations = [EnumTypesSpecCreate.as(CQL::BaseMigration.class), EnumTypesSpecDrop.as(CQL::BaseMigration.class)]
        with_enum_migrations(schema, migrations) do |migrator|
          migrator.up
          schema.database.enums.map(&.name).should eq(["ent_mood"])
          schema.database.column?(:ent_people, :was).should be_false

          migrator.rollback(1)
          schema.database.enums.map { |type| {type.name, type.values} }.should eq([
            {"ent_mood", %w[sad fine happy]}, {"ent_size", %w[small large]},
          ])
          schema.database.table(:ent_people).column(:was).try(&.enum_type).should eq("ent_mood")
        end
      ensure
        begin
          drop_enum_objects(schema)
        ensure
          schema.close
        end
      end
    end
  end
end
