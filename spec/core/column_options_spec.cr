require "../spec_helper"

abstract class OptionsSpecMigration < CQL::BaseMigration
end

class OptionsSpecCreate < OptionsSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :opt_migrated do
      primary :id, Int64
      text :note, null: true, comment: "free text"
    end
  end
end

class OptionsSpecChange < OptionsSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    remove_column :opt_migrated, :note, String, null: true, comment: "free text"
    add_column :opt_migrated, :nick, String, collation: "C", comment: "shown in lists"
    add_column :opt_migrated, :seen_at, Time, precision: 2
  end
end

private def options_schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
  schema = case adapter
           in .sq_lite?
             CQL::Schema.new(name, "sqlite3://%3Amemory%3A?initial_pool_size=0", adapter)
           in .my_sql?
             CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter,
               source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
           in .postgres?, .cockroach_db?
             CQL::Schema.new(name, "postgres://localhost:1/none?initial_pool_size=0", adapter)
           end
  schema.table :opt_people do
    primary :id, Int64
    varchar :name, size: 80, collation: options_collation(schema), comment: "as on the passport"
    text :bio, null: true, comment: "it's free text \\ unchecked"
    integer :age, comment: "in years"
    timestamp :seen_at, null: true, precision: 6
    timestamp :left_at, null: true
    timestamps precision: 0
  end
  schema
end

# A collation each database has.
private def options_collation(schema : CQL::Schema) : String
  case schema.adapter
  in .sq_lite?                  then "NOCASE"
  in .my_sql?                   then "utf8mb4_bin"
  in .postgres?, .cockroach_db? then "C"
  end
end

private def options_alter(schema : CQL::Schema, &) : CQL::AlterTable
  alter_table = CQL::AlterTable.new(schema.tables[:opt_people], schema)
  with alter_table yield
  alter_table
end

private def with_live_sqlite(name : Symbol, &)
  db_file = File.join(Dir.tempdir, "cql_column_options_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(name, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    yield schema
  ensure
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

describe "column options" do
  describe "in a table block" do
    it "writes the collation, precision and comment statements on PostgreSQL" do
      schema = options_schema(CQL::Adapter::Postgres, :options_pg)
      statements = schema.opt_people.create_statements
      create = statements.first
      create.should contain(%(name VARCHAR(80) COLLATE "C" NOT NULL))
      create.should contain(%(seen_at TIMESTAMP(6),))
      create.should contain(%(left_at TIMESTAMP,))
      create.should contain(%(created_at TIMESTAMP(0) DEFAULT CURRENT_TIMESTAMP NOT NULL))
      create.should_not contain("COMMENT")
      statements[1..].should eq([
        %(COMMENT ON COLUMN opt_people.name IS 'as on the passport'),
        %(COMMENT ON COLUMN opt_people.bio IS E'it''s free text \\\\ unchecked'),
        %(COMMENT ON COLUMN opt_people.age IS 'in years'),
      ])
    end

    it "writes the same on CockroachDB" do
      schema = options_schema(CQL::Adapter::CockroachDB, :options_crdb)
      statements = schema.opt_people.create_statements
      statements.first.should contain(%(name VARCHAR(80) COLLATE "C" NOT NULL))
      statements.first.should contain(%(seen_at TIMESTAMP(6),))
      statements.size.should eq(4)
      statements.last.should eq(%(COMMENT ON COLUMN opt_people.age IS 'in years'))
    end

    it "keeps the comment in the definition on MySQL, and the default at the column's precision" do
      schema = options_schema(CQL::Adapter::MySql, :options_mysql)
      statements = schema.opt_people.create_statements
      statements.size.should eq(1)
      create = statements.first
      create.should contain("name VARCHAR(80) COLLATE utf8mb4_bin NOT NULL COMMENT 'as on the passport'")
      create.should contain("bio VARCHAR(255) COMMENT 'it''s free text \\\\ unchecked'")
      create.should contain("age INT NOT NULL COMMENT 'in years'")
      create.should contain("seen_at DATETIME(6),")
      create.should contain("left_at DATETIME(3),")
      create.should contain("created_at DATETIME(0) DEFAULT NOW(0) NOT NULL")
      create.should contain("updated_at DATETIME(0) DEFAULT NOW(0) NOT NULL")
    end

    it "keeps the collation on SQLite, which has neither precision nor comments" do
      schema = options_schema(CQL::Adapter::SQLite, :options_sqlite)
      statements = schema.opt_people.create_statements
      statements.size.should eq(1)
      create = statements.first
      create.should contain(%(name TEXT COLLATE NOCASE NOT NULL))
      create.should contain(%(seen_at TIMESTAMP,))
      create.should_not contain("COMMENT")
      schema.opt_people.columns[:age].comment.should eq("in years")
    end

    it "takes several options at once, and a comment on a date" do
      schema = CQL::Schema.new(:options_several, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
      schema.table :opt_several do
        timestamp :at, comment: "when", precision: 2, null: true
        timestamp :zoned_at, precision: 1, sql_type: :timestamptz, comment: "with its zone"
        date :born_on, comment: "no time"
        varchar :code, comment: "short", collation: "C", size: 8
      end
      schema.opt_several.create_statements.should eq([
        %(CREATE TABLE IF NOT EXISTS opt_several (at TIMESTAMP(2), zoned_at TIMESTAMPTZ(1) NOT NULL, born_on DATE NOT NULL, code VARCHAR(8) COLLATE "C" NOT NULL)),
        "COMMENT ON COLUMN opt_several.at IS 'when'",
        "COMMENT ON COLUMN opt_several.zoned_at IS 'with its zone'",
        "COMMENT ON COLUMN opt_several.born_on IS 'no time'",
        "COMMENT ON COLUMN opt_several.code IS 'short'",
      ])
    end

    it "takes the options on column, and a collation given as a symbol" do
      schema = CQL::Schema.new(:options_column, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
      schema.table :opt_things do
        primary :id, Int64
        column :code, String, collation: :C, comment: "short", null: true
        column :at, Time, precision: 3, sql_type: :timestamptz
        references :opt_thing, to: :opt_things, column: :parent_id, null: true, comment: "the thing above"
      end
      statements = schema.opt_things.create_statements
      statements.first.should contain(%(code VARCHAR COLLATE "C",))
      statements.first.should contain(%(at TIMESTAMPTZ(3) NOT NULL))
      statements.should contain(%(COMMENT ON COLUMN opt_things.code IS 'short'))
      statements.should contain(%(COMMENT ON COLUMN opt_things.parent_id IS 'the thing above'))
    end
  end

  describe "refusals" do
    it "refuses a collation that is not a name" do
      schema = CQL::Schema.new(:options_hostile, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
      [%(C"; DROP TABLE users; --), "", "en US", "1c", "NOCASE--", "C-", "a/*b"].each do |name|
        expect_raises(ArgumentError, "Invalid collation name") do
          schema.table(:opt_hostile) { text :name, collation: name }
        end
      end
      schema.table(:opt_icu) { text :name, collation: "en-US-x-icu" }
      schema.opt_icu.create_sql.should contain(%(name VARCHAR COLLATE "en-US-x-icu"))
    end

    it "refuses a collation on a column that is not text" do
      schema = CQL::Schema.new(:options_typed, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
      expect_raises(ArgumentError, "collation: applies to String columns, and age is Int32") do
        schema.table(:opt_typed) { column :age, Int32, collation: "C" }
      end
    end

    it "refuses a precision outside 0 to 6, and on a column that is not a timestamp" do
      schema = CQL::Schema.new(:options_precision, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
      expect_raises(ArgumentError, "precision: must be between 0 and 6 for the timestamp at, got 7") do
        schema.table(:opt_precise) { timestamp :at, precision: 7 }
      end
      expect_raises(ArgumentError, "precision: must be between 0 and 6") do
        schema.table(:opt_negative) { timestamp :at, precision: -1 }
      end
      expect_raises(ArgumentError, "precision: applies to timestamp columns, and name is String") do
        schema.table(:opt_text) { column :name, String, precision: 3 }
      end
    end
  end

  describe "in an alter block" do
    it "adds a column with its options, and undoes it" do
      schema = options_schema(CQL::Adapter::Postgres, :options_alter_pg)
      alter_table = options_alter(schema) do
        add_column :nickname, String, collation: "C", comment: "shown in lists"
        add_column :joined_at, Time, precision: 3
        add_timestamps null: true, precision: 6
      end
      generator = schema.new_generator
      alter_table.statements(generator).should eq([
        %(ALTER TABLE opt_people ADD COLUMN nickname VARCHAR COLLATE "C"),
        %(COMMENT ON COLUMN opt_people.nickname IS 'shown in lists'),
        %(ALTER TABLE opt_people ADD COLUMN joined_at TIMESTAMP(3)),
        %(ALTER TABLE opt_people ADD COLUMN created_at TIMESTAMP(6) DEFAULT CURRENT_TIMESTAMP),
        %(ALTER TABLE opt_people ADD COLUMN updated_at TIMESTAMP(6) DEFAULT CURRENT_TIMESTAMP),
      ])
      alter_table.inverse_statements(generator).last(3).should eq([
        %(ALTER TABLE opt_people DROP COLUMN joined_at),
        %(COMMENT ON COLUMN opt_people.nickname IS NULL),
        %(ALTER TABLE opt_people DROP COLUMN nickname),
      ])
      schema.opt_people.columns[:nickname].comment.should eq("shown in lists")
    end

    it "sets the comment again when a removed column comes back" do
      schema = options_schema(CQL::Adapter::Postgres, :options_remove_pg)
      alter_table = options_alter(schema) do
        remove_column :age, Int32, null: false, comment: "in years"
      end
      generator = schema.new_generator
      alter_table.statements(generator).should eq([
        %(COMMENT ON COLUMN opt_people.age IS NULL),
        %(ALTER TABLE opt_people DROP COLUMN age),
      ])
      alter_table.inverse_statements(generator).should eq([
        %(ALTER TABLE opt_people ADD COLUMN age INTEGER NOT NULL),
        %(COMMENT ON COLUMN opt_people.age IS 'in years'),
      ])
    end

    it "writes one statement per column on MySQL and SQLite" do
      mysql = options_schema(CQL::Adapter::MySql, :options_alter_mysql)
      alter_table = options_alter(mysql) do
        add_column :nickname, String, collation: :utf8mb4_bin, comment: "shown in lists"
        add_timestamps precision: 6
      end
      alter_table.statements(mysql.new_generator).should eq([
        "ALTER TABLE opt_people ADD COLUMN nickname VARCHAR(255) COLLATE utf8mb4_bin COMMENT 'shown in lists'",
        "ALTER TABLE opt_people ADD COLUMN created_at DATETIME(6) DEFAULT NOW(6) NOT NULL",
        "ALTER TABLE opt_people ADD COLUMN updated_at DATETIME(6) DEFAULT NOW(6) NOT NULL",
      ])
      alter_table.inverse_statements(mysql.new_generator).size.should eq(3)

      sqlite = options_schema(CQL::Adapter::SQLite, :options_alter_sqlite)
      alter_table = options_alter(sqlite) do
        add_column :nickname, String, collation: "NOCASE", comment: "shown in lists"
      end
      alter_table.statements(sqlite.new_generator).should eq([%(ALTER TABLE opt_people ADD COLUMN nickname TEXT COLLATE NOCASE)])
    end

    it "restates the collation and the comment when MySQL redefines the column" do
      mysql = options_schema(CQL::Adapter::MySql, :options_modify_mysql)
      alter_table = options_alter(mysql) do
        change_null :name, true
        change_column :age, Int64
        rename_column :name, :full_name
      end
      alter_table.statements(mysql.new_generator).should eq([
        "ALTER TABLE opt_people MODIFY COLUMN name VARCHAR(80) COLLATE utf8mb4_bin COMMENT 'as on the passport'",
        "ALTER TABLE opt_people MODIFY COLUMN age BIGINT NOT NULL COMMENT 'in years'",
        "ALTER TABLE opt_people CHANGE name full_name VARCHAR(80) COLLATE utf8mb4_bin COMMENT 'as on the passport'",
      ])
    end

    it "keeps the collation when PostgreSQL changes the column's type" do
      schema = options_schema(CQL::Adapter::Postgres, :options_retype_pg)
      alter_table = options_alter(schema) do
        change_column :name, String
        change_column :seen_at, Time
      end
      alter_table.statements(schema.new_generator).should eq([
        %(ALTER TABLE opt_people ALTER COLUMN name TYPE VARCHAR COLLATE "C"),
        "ALTER TABLE opt_people ALTER COLUMN seen_at TYPE TIMESTAMP(6)",
      ])
      schema.opt_people.columns[:name].comment.should eq("as on the passport")
    end
  end

  describe "read back" do
    it "reads a SQLite column's collation" do
      with_live_sqlite(:options_live_sqlite) do |schema|
        schema.table :opt_live do
          primary :id, Int64
          text :name, collation: "NOCASE", comment: "kept in the declaration"
          text :plain
          timestamp :at, precision: 3
        end
        schema.opt_live.create!
        schema.exec(%(INSERT INTO opt_live (name, plain, at) VALUES ('Ada', 'x', '2026-01-01')))
        schema.exec(%(INSERT INTO opt_live (name, plain, at) VALUES ('bob', 'x', '2026-01-01')))
        schema.with_connection(&.query_all("SELECT name FROM opt_live WHERE name = 'ADA'", as: String)).should eq(["Ada"])

        columns = schema.database.columns(:opt_live)
        columns.map { |column| {column.name, column.collation, column.comment, column.precision} }.should eq([
          {"id", nil, nil, nil}, {"name", "NOCASE", nil, nil}, {"plain", nil, nil, nil}, {"at", nil, nil, nil},
        ])
      end
    end

    it "dumps a SQLite collation, and the dump declares the same table" do
      with_live_sqlite(:options_dump_sqlite) do |schema|
        schema.exec(%(CREATE TABLE opt_dumped (id INTEGER PRIMARY KEY, name TEXT COLLATE "NOCASE" NOT NULL, code VARCHAR(10) collate rtrim, raw TEXT COLLATE BINARY, note TEXT DEFAULT 'a, COLLATE b', rank INTEGER COLLATE NOCASE)))
        content = CQL::SchemaDump.new(schema).generate_schema_content(:OptDumped, :opt_dumped)
        content.should contain(%(text :name, collation: "NOCASE"\n))
        content.should contain(%(text :code, null: true, collation: "rtrim"\n))
        content.should contain(%(text :raw, null: true\n))
        content.should contain(%(text :note, null: true, default: "'a, COLLATE b'"\n))
        content.should contain(%(integer :rank, null: true\n))
        content.should contain(%(column "rank" is written without its collation ("NOCASE"): it is not text))

        with_live_sqlite(:options_redump_sqlite) do |copy|
          copy.table :opt_dumped do
            primary :id, Int64
            text :name, collation: "NOCASE"
            text :code, null: true, collation: "rtrim"
          end
          copy.opt_dumped.create!
          again = CQL::SchemaDump.new(copy).generate_schema_content(:OptDumped, :opt_dumped)
          again.should contain(%(text :name, collation: "NOCASE"\n))
          again.should contain(%(text :code, null: true, collation: "rtrim"\n))
        end
      end
    end

    it "reads collation, precision and comment on a live PostgreSQL, through create and alter" do
      require_postgres!
      schema = CQL::Schema.new(:options_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP TABLE IF EXISTS opt_live")
        schema.table :opt_live do
          primary :id, Int64
          text :name, collation: "C", comment: "it's the \\ name"
          timestamp :at, precision: 3
          timestamp :usual_at
          timestamps precision: 0
        end
        schema.opt_live.create!
        schema.alter :opt_live do
          add_column :nickname, String, collation: "C", comment: "shown in lists"
          add_column :seen_at, Time, precision: 0
        end

        read = schema.database.columns(:opt_live).to_h { |column| {column.name, {column.collation, column.comment, column.precision}} }
        read.should eq({
          "id"         => {nil, nil, nil},
          "name"       => {"C", "it's the \\ name", nil},
          "at"         => {nil, nil, 3},
          "usual_at"   => {nil, nil, nil},
          "created_at" => {nil, nil, 0},
          "updated_at" => {nil, nil, 0},
          "nickname"   => {"C", "shown in lists", nil},
          "seen_at"    => {nil, nil, 0},
        })

        content = CQL::SchemaDump.new(schema).generate_schema_content(:OptLive, :opt_live)
        content.should contain(%(text :name, collation: "C", comment: "it's the \\\\ name"\n))
        content.should contain(%(timestamp :at, precision: 3\n))
        content.should contain(%(timestamp :usual_at\n))
        content.should contain(%(timestamps precision: 0\n))

        schema.alter(:opt_live) { remove_column :nickname, String, collation: "C", comment: "shown in lists" }
        schema.database.column?(:opt_live, :nickname).should be_false

        schema.alter(:opt_live) { change_column :name, String }
        name = schema.database.columns(:opt_live).find!(&.name.==("name"))
        {name.collation, name.comment}.should eq({"C", "it's the \\ name"})
      ensure
        schema.exec("DROP TABLE IF EXISTS opt_live")
        schema.close
      end
    end
  end

  describe "the SQLite table scanner" do
    it "finds a column's collation in odd DDL" do
      sql = <<-SQL
        CREATE TABLE "odd" (
          "first name" TEXT COLLATE NOCASE, [check] TEXT collate rtrim CHECK (length([check]) > 0),
          plain TEXT DEFAULT ('x' COLLATE NOCASE), -- COLLATE nocase
          sized VARCHAR(10, 2) NOT NULL COLLATE "my coll",
          total TEXT GENERATED ALWAYS AS (plain || 'y') STORED COLLATE NOCASE,
          CONSTRAINT both UNIQUE (plain COLLATE NOCASE, sized),
          later TEXT COLLATE RTRIM)
        SQL
      table_sql = CQL::SchemaDump::SqliteTableSql.new(sql)
      %w[first\ name CHECK plain sized total later both missing].map { |name| table_sql.collation(name.gsub("\\", "")) }.should eq(
        ["NOCASE", "rtrim", nil, "my coll", "NOCASE", "RTRIM", nil, nil])
    end
  end

  describe "the dump" do
    it "leaves a note for a primary key's collation" do
      with_live_sqlite(:options_notes) do |schema|
        schema.exec(%(CREATE TABLE opt_noted (code TEXT PRIMARY KEY COLLATE NOCASE, name TEXT)))
        content = CQL::SchemaDump.new(schema).generate_schema_content(:OptNoted, :opt_noted)
        content.should contain(%(the collation of the primary key "code" is not kept ("NOCASE")))
      end
    end
  end

  describe "in a migration" do
    it "sets comments on the way up and again on the way down, on a live PostgreSQL" do
      require_postgres!
      original = CQL::Migrator.migrations
      schema = CQL::Schema.new(:options_migrated_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        %w[opt_migrated opt_migrations].each { |name| schema.exec("DROP TABLE IF EXISTS #{name}") }
        CQL::Migrator.migrations = [OptionsSpecCreate, OptionsSpecChange].map(&.as(CQL::BaseMigration.class))
        migrator = CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :opt_migrations, auto_sync: false))
        options = -> { schema.database.columns(:opt_migrated).to_h { |column| {column.name, {column.collation, column.comment, column.precision}} } }

        migrator.up
        options.call.should eq({"id" => {nil, nil, nil}, "nick" => {"C", "shown in lists", nil}, "seen_at" => {nil, nil, 2}})
        schema.exec("COMMENT ON COLUMN opt_migrated.id IS 'the key'")
        schema.exec(%(DROP COLLATION IF EXISTS "opt coll"))
        schema.exec(%(CREATE COLLATION "opt coll" FROM "C"))
        schema.exec(%(ALTER TABLE opt_migrated ADD COLUMN odd TEXT COLLATE "opt coll"))
        dump = CQL::SchemaDump.new(schema).generate_schema_content(:OptMigrated, :opt_migrated)
        dump.should contain(%(the comment of the primary key "id" is not kept ("the key")))
        dump.should contain(%(text :odd, sql_type: :text, null: true\n))
        dump.should contain(%(column "odd" is written without its collation ("opt coll")))
        schema.exec("ALTER TABLE opt_migrated DROP COLUMN odd")

        migrator.rollback
        options.call.should eq({"id" => {nil, "the key", nil}, "note" => {nil, "free text", nil}})
      ensure
        CQL::Migrator.migrations = original
        %w[opt_migrated opt_migrations].each { |name| schema.exec("DROP TABLE IF EXISTS #{name}") }
        schema.exec(%(DROP COLLATION IF EXISTS "opt coll"))
        schema.close
      end
    end
  end

  describe "the MySQL inspector" do
    it "keeps a collation that is not the table's, a precision that is not 3, and a comment that is not empty" do
      rows = [
        {"name", "varchar", "utf8mb4_bin", "as on the passport", nil},
        {"bio", "text", "utf8mb4_0900_ai_ci", "", nil},
        {"seen_at", "datetime", nil, "", 6_i64},
        {"left_at", "datetime", nil, "", 3_i64},
        {"took", "time", nil, "", 6_i64},
      ] of CQL::SchemaDump::MysqlInspector::OptionRow
      options = CQL::SchemaDump::MysqlInspector.column_options(rows, "utf8mb4_0900_ai_ci")
      options.transform_values { |option| {option.collation, option.comment, option.precision} }.should eq({
        "name"    => {"utf8mb4_bin", "as on the passport", nil},
        "bio"     => {nil, nil, nil},
        "seen_at" => {nil, nil, 6},
        "left_at" => {nil, nil, nil},
        "took"    => {nil, nil, nil},
      })
    end
  end
end
