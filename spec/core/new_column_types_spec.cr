require "../spec_helper"

abstract class ColumnTypesSpecMigration < CQL::BaseMigration
end

class ColumnTypesSpecCreate < ColumnTypesSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :typ_migrated do
      primary :id, Int64
      time :opens_at
      enum_column :status, values: %w[draft live], default: "draft"
    end
    add_column :typ_migrated, :closes_at, CQL::TimeOfDay
    add_column :typ_migrated, :seen_at, Time, zone: true
  end
end

private def types_schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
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

private def shops_schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
  schema = types_schema(adapter, name)
  schema.table :typ_shops do
    primary :id, Int64
    time :opens_at
    time :closes_at, precision: 0, null: true
    timestamptz :seen_at, precision: 3
    timestamp :made_at, zone: true
    enum_column :status, values: ["draft", "live", "it's"], default: "draft"
  end
  schema
end

private def types_alter(schema : CQL::Schema, &) : CQL::AlterTable
  alter_table = CQL::AlterTable.new(schema.tables[:typ_shops], schema)
  with alter_table yield
  alter_table
end

private def with_types_sqlite(name : Symbol, &)
  db_file = File.join(Dir.tempdir, "cql_column_types_#{Process.pid}_#{Random::Secure.hex(4)}.db")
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

private STATUS_CHECK = %(CONSTRAINT chk_typ_shops_status_values CHECK (status IN ('draft', 'live', 'it''s')))

describe "time, timestamptz, enum and array columns" do
  describe "in CREATE TABLE" do
    it "writes time, timestamptz and an enum's check on PostgreSQL and CockroachDB" do
      {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB}.each do |adapter|
        shops_schema(adapter, adapter.postgres? ? :typ_create_pg : :typ_create_crdb).typ_shops.create_sql.should eq(
          "CREATE TABLE IF NOT EXISTS typ_shops (id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " \
          "opens_at TIME NOT NULL, closes_at TIME(0), seen_at TIMESTAMPTZ(3) NOT NULL, made_at TIMESTAMPTZ NOT NULL, " \
          "status VARCHAR DEFAULT 'draft' NOT NULL, #{STATUS_CHECK})")
      end
    end

    it "writes ENUM and no check on MySQL, which keeps its one timestamp type" do
      shops_schema(CQL::Adapter::MySql, :typ_create_mysql).typ_shops.create_sql.should eq(
        "CREATE TABLE IF NOT EXISTS typ_shops (id BIGINT PRIMARY KEY AUTO_INCREMENT, " \
        "opens_at TIME NOT NULL, closes_at TIME(0), seen_at DATETIME(3) NOT NULL, made_at DATETIME(3) NOT NULL, " \
        "status ENUM('draft', 'live', 'it''s') DEFAULT 'draft' NOT NULL)")
    end

    it "writes TIME without digits and the check on SQLite" do
      shops_schema(CQL::Adapter::SQLite, :typ_create_sqlite).typ_shops.create_sql.should eq(
        "CREATE TABLE IF NOT EXISTS typ_shops (id INTEGER PRIMARY KEY AUTOINCREMENT, " \
        "opens_at TIME NOT NULL, closes_at TIME, seen_at TIMESTAMP NOT NULL, made_at TIMESTAMP NOT NULL, " \
        "status TEXT DEFAULT 'draft' NOT NULL, #{STATUS_CHECK})")
    end
  end

  describe "time" do
    it "takes 0 to 6 fractional digits" do
      schema = types_schema(CQL::Adapter::Postgres, :typ_time_digits)
      expect_raises(ArgumentError, "precision: must be between 0 and 6 for the time opens_at, got 7") do
        schema.table(:typ_bad_time) { time :opens_at, precision: 7 }
      end
    end

    it "is read as the time since midnight, and as text on SQLite" do
      shops_schema(CQL::Adapter::Postgres, :typ_time_model_pg).typ_shops.columns[:opens_at].model_type.should eq("Time::Span")
      shops_schema(CQL::Adapter::MySql, :typ_time_model_mysql).typ_shops.columns[:opens_at].model_type.should eq("Time::Span")
      shops_schema(CQL::Adapter::SQLite, :typ_time_model_sqlite).typ_shops.columns[:opens_at].model_type.should eq("String")
    end
  end

  describe "zone:" do
    it "is refused on a column that is not a timestamp" do
      schema = types_schema(CQL::Adapter::Postgres, :typ_zone_refused)
      expect_raises(ArgumentError, "zone: applies to timestamp columns, and visits is Int32") do
        schema.table(:typ_bad_zone) { column :visits, Int32, zone: true }
      end
    end

    it "stays on a copy of the declaration" do
      schema = shops_schema(CQL::Adapter::Postgres, :typ_zone_copy)
      schema.typ_shops.copy_declaration(schema).create_sql.should contain("made_at TIMESTAMPTZ NOT NULL")
    end
  end

  describe "enum_column" do
    it "refuses an empty list and a value given twice" do
      schema = types_schema(CQL::Adapter::Postgres, :typ_enum_values)
      expect_raises(ArgumentError, "values: needs at least one value for the enum status") do
        schema.table(:typ_enum_empty) { enum_column :status, values: [] of String }
      end
      expect_raises(ArgumentError, %(values: holds "live" twice for the enum status)) do
        schema.table(:typ_enum_twice) { enum_column :status, values: %w[draft live live] }
      end
    end

    # MySQL allows ENUM('', 'a'), and the dump writes what it reads: the declaration has to take it.
    it "takes an empty value" do
      CQL::SchemaDump::Inspector.enum_values("enum('','a')").should eq(["", "a"])
      schema = types_schema(CQL::Adapter::MySql, :typ_enum_blank)
      schema.table(:typ_enums) { enum_column :kind, values: ["", "a"] }
      schema.typ_enums.create_sql.should contain("kind ENUM('', 'a') NOT NULL")
    end

    it "writes hostile values as literals" do
      values = ["a'); DROP TABLE typ_enums; --", "back\\slash"]
      postgres = types_schema(CQL::Adapter::Postgres, :typ_enum_hostile_pg)
      postgres.table(:typ_enums) { enum_column :kind, values: values }
      postgres.typ_enums.create_sql.should contain("CHECK (kind IN ('a''); DROP TABLE typ_enums; --', E'back\\\\slash'))")
      mysql = types_schema(CQL::Adapter::MySql, :typ_enum_hostile_mysql)
      mysql.table(:typ_enums) { enum_column :kind, values: values }
      mysql.typ_enums.create_sql.should contain("kind ENUM('a''); DROP TABLE typ_enums; --', 'back\\\\slash') NOT NULL")
    end

    it "names the column in its check as the column's definition names it" do
      plain = types_schema(CQL::Adapter::Postgres, :typ_enum_case)
      plain.table(:typ_enums) { enum_column :Kind, values: %w[a b] }
      plain.typ_enums.create_sql.should contain("Kind VARCHAR NOT NULL, CONSTRAINT chk_typ_enums_Kind_values CHECK (Kind IN ('a', 'b'))")
      quoted = CQL::Schema.new(:typ_enum_case_quoted, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres, quote_identifiers: true)
      quoted.table(:typ_enums) { enum_column :Kind, values: %w[a b] }
      quoted.typ_enums.create_sql.should contain(%("Kind" VARCHAR NOT NULL))
      quoted.typ_enums.create_sql.should contain(%(CHECK ("Kind" IN ('a', 'b'))))
    end

    it "names its check after the table and the column, or as check_name: says" do
      schema = types_schema(CQL::Adapter::Postgres, :typ_enum_names)
      schema.table(:typ_enums) do
        enum_column :kind, values: %w[a b]
        enum_column :state, values: %w[on off], check_name: :state_known, null: true, comment: "on or off"
      end
      schema.typ_enums.check_constraints.map(&.name).should eq(["chk_typ_enums_kind_values", "state_known"])
      schema.typ_enums.columns[:state].comment.should eq("on or off")
      schema.typ_enums.copy_declaration(schema).create_sql.should eq(schema.typ_enums.create_sql)
    end
  end

  describe "array: true" do
    it "declares an array of the column's type on PostgreSQL and CockroachDB" do
      {CQL::Adapter::Postgres => "INTEGER[]", CQL::Adapter::CockroachDB => "INT4[]"}.each do |adapter, integers|
        schema = types_schema(adapter, adapter.postgres? ? :typ_array_pg : :typ_array_crdb)
        schema.table :typ_lists do
          integer :scores, array: true
          text :tags, array: true, null: true
          decimal :prices, precision: 6, scale: 2, array: true
          timestamptz :seen, precision: 3, array: true
          time :slots, array: true
          column :ids, UUID, array: true
        end
        schema.typ_lists.create_sql.should eq(
          "CREATE TABLE IF NOT EXISTS typ_lists (scores #{integers} NOT NULL, tags VARCHAR[], " \
          "prices NUMERIC(6, 2)[] NOT NULL, seen TIMESTAMPTZ(3)[] NOT NULL, slots TIME[] NOT NULL, ids UUID[] NOT NULL)")
      end
    end

    it "raises on MySQL and SQLite, naming what to use" do
      mysql = types_schema(CQL::Adapter::MySql, :typ_array_mysql)
      mysql.table(:typ_lists) { integer :scores, array: true }
      error = expect_raises(CQL::MySqlUnsupportedFeatureError, "MySQL does not support array columns") { mysql.typ_lists.create_sql }
      error.message.to_s.should contain("store the list as JSON")
      sqlite = types_schema(CQL::Adapter::SQLite, :typ_array_sqlite)
      sqlite.table(:typ_lists) { integer :scores, array: true }
      expect_raises(CQL::SQLiteUnsupportedFeatureError, "SQLite does not support array columns") { sqlite.typ_lists.create_sql }
    end
  end

  describe "in schema.alter" do
    it "adds a time, an array and a zoned timestamp, and removes them again" do
      schema = shops_schema(CQL::Adapter::Postgres, :typ_alter_pg)
      generator = schema.new_generator
      added = types_alter(schema) do
        add_column :lunch_at, CQL::TimeOfDay, precision: 0
        add_column :codes, Int64, array: true
        add_column :checked_at, Time, zone: true, null: false
      end
      added.statements(generator).should eq([
        "ALTER TABLE typ_shops ADD COLUMN lunch_at TIME(0)",
        "ALTER TABLE typ_shops ADD COLUMN codes BIGINT[]",
        "ALTER TABLE typ_shops ADD COLUMN checked_at TIMESTAMPTZ NOT NULL",
      ])
      schema.typ_shops.columns[:lunch_at].should be_a(CQL::TimeOfDayColumn(String))
      added.inverse_statements(generator).should eq([
        "ALTER TABLE typ_shops DROP COLUMN checked_at",
        "ALTER TABLE typ_shops DROP COLUMN codes",
        "ALTER TABLE typ_shops DROP COLUMN lunch_at",
      ])

      removed = types_alter(schema) do
        remove_column :lunch_at, CQL::TimeOfDay, precision: 0
        remove_column :codes, Int64, array: true
      end
      removed.inverse_statements(generator).should eq([
        "ALTER TABLE typ_shops ADD COLUMN codes BIGINT[]",
        "ALTER TABLE typ_shops ADD COLUMN lunch_at TIME(0)",
      ])
    end

    it "keeps array and zone when a column's type changes" do
      schema = types_schema(CQL::Adapter::Postgres, :typ_change_pg)
      schema.table :typ_shops do
        integer :scores, array: true
        timestamptz :seen_at
      end
      changed = types_alter(schema) { change_column :scores, Int64, from: Int32 }
      changed.statements(schema.new_generator).join(" ").should contain("TYPE BIGINT[]")
      changed.inverse_statements(schema.new_generator).join(" ").should contain("TYPE INTEGER[]")
      schema.typ_shops.columns[:scores].as(CQL::Column(Int64)).array?.should be_true
      types_alter(schema) { change_column :seen_at, Time }.statements(schema.new_generator).join(" ").should contain("TYPE TIMESTAMPTZ")
    end

    it "adds a decimal array, and refuses a size on a decimal" do
      schema = shops_schema(CQL::Adapter::Postgres, :typ_alter_decimal_array)
      types_alter(schema) { add_column :prices, CQL::Decimal, array: true }.statements(schema.new_generator)
        .should eq(["ALTER TABLE typ_shops ADD COLUMN prices NUMERIC[]"])
      expect_raises(ArgumentError, "size:, sql_type:, collation: and zone: do not apply to the decimal balance") do
        types_alter(schema) { add_column :balance, CQL::Decimal, size: 8 }
      end
    end

    it "refuses the options that mean nothing for a time of day" do
      schema = shops_schema(CQL::Adapter::Postgres, :typ_alter_refused)
      expect_raises(ArgumentError, "size:, sql_type:, collation: and zone: do not apply to the time of day lunch_at") do
        types_alter(schema) { add_column :lunch_at, CQL::TimeOfDay, size: 8 }
      end
    end

    # Regression: without precision: or scale: the general add_column was chosen, and the SQL could not be built.
    it "adds a decimal named CQL::Decimal without a size" do
      schema = shops_schema(CQL::Adapter::Postgres, :typ_alter_decimal)
      generator = schema.new_generator
      added = types_alter(schema) { add_column :balance, CQL::Decimal }
      added.statements(generator).should eq(["ALTER TABLE typ_shops ADD COLUMN balance NUMERIC"])
      schema.typ_shops.columns[:balance].should be_a(CQL::DecimalColumn(String))
      types_alter(schema) { remove_column :balance, CQL::Decimal }.inverse_statements(generator)
        .should eq(["ALTER TABLE typ_shops ADD COLUMN balance NUMERIC"])
    end
  end

  describe "in a program of its own" do
    # The compiler types `change_column` first here, and met `CQL::PrimaryKey(UUID)` only afterwards.
    it "compiles when a column is changed before a UUID primary key is declared" do
      success, _output, error = Snippets.compile <<-CRYSTAL
        require "./src/cql"

        schema = CQL::Schema.new(:compiled, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
        schema.table :accounts do
          primary :id, Int64
          text :name
        end
        schema.tables[:accounts].create_statements
        CQL::AlterTable.new(schema.tables[:accounts], schema).change_column :name, String
        schema.table :tokens do
          primary :id, UUID
        end
        CRYSTAL
      error.should eq("")
      success.should be_true
    end
  end

  describe "what the inspectors read" do
    it "tells a time of day from other types" do
      CQL::SchemaDump::Inspector.time_of_day("TIME").should eq({true, nil})
      CQL::SchemaDump::Inspector.time_of_day("time(3)").should eq({true, 3})
      CQL::SchemaDump::Inspector.time_of_day("TIMESTAMP").should eq({false, nil})
      CQL::SchemaDump::Inspector.time_of_day("DATETIME(3)").should eq({false, nil})
    end

    it "reads the values of a MySQL enum, with its quotes and backslashes" do
      CQL::SchemaDump::Inspector.enum_values("enum('draft','live')").should eq(%w[draft live])
      CQL::SchemaDump::Inspector.enum_values("enum('it''s','a,b','back\\\\slash')").should eq(["it's", "a,b", "back\\slash"])
      CQL::SchemaDump::Inspector.enum_values("varchar(255)").should be_nil
    end

    it "reports the digits of timestamps and times of day only" do
      CQL::SchemaDump::PostgresInspector.timestamp_precision("time without time zone", 3).should eq(3)
      CQL::SchemaDump::PostgresInspector.timestamp_precision("timestamp with time zone", 6).should be_nil
      CQL::SchemaDump::PostgresInspector.timestamp_precision("time with time zone", 3).should be_nil
      CQL::SchemaDump::PostgresInspector.timestamp_precision("interval", 3).should be_nil
    end

    it "reads the size of a PostgreSQL array's element" do
      CQL::SchemaDump::PostgresInspector.element_size("numeric(6,2)").should eq({nil, 6, 2})
      CQL::SchemaDump::PostgresInspector.element_size("numeric(6)").should eq({nil, 6, 0})
      CQL::SchemaDump::PostgresInspector.element_size("timestamp(3) without time zone").should eq({3, nil, nil})
      CQL::SchemaDump::PostgresInspector.element_size("integer").should eq({nil, nil, nil})
    end
  end

  describe "on a live SQLite" do
    it "creates, holds an enum to its values, reads back and dumps a time and an enum" do
      with_types_sqlite(:typ_live_sqlite) do |schema|
        schema.table :typ_shops do
          primary :id, Int64
          time :opens_at
          enum_column :status, values: %w[draft live], default: "draft"
        end
        schema.typ_shops.create!
        schema.insert.into(:typ_shops).values(opens_at: "09:30:00", status: "live").commit
        expect_raises(Exception) { schema.insert.into(:typ_shops).values(opens_at: "10:00:00", status: "gone").commit }
        schema.query.from(:typ_shops).select(:opens_at, :status).where(opens_at: "09:30:00")
          .all({opens_at: String, status: String}).should eq([{opens_at: "09:30:00", status: "live"}])

        opens_at = schema.database.columns(:typ_shops).find!(&.name.==("opens_at"))
        {opens_at.type, opens_at.time_of_day?}.should eq({"String", true})
        schema.database.checks(:typ_shops).map(&.name).should eq(["chk_typ_shops_status_values"])

        content = CQL::SchemaDump.new(schema).generate_schema_content(:TypLiveSqlite, :typ_live_sqlite)
        content.should contain("    time :opens_at\n")
        content.should contain(%(name: "chk_typ_shops_status_values"\n))
      end
    end

    it "runs a change with the new types up and down" do
      with_types_sqlite(:typ_migration_sqlite) do |schema|
        original = CQL::Migrator.migrations
        begin
          CQL::Migrator.migrations = [ColumnTypesSpecCreate.as(CQL::BaseMigration.class)]
          migrator = CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :typ_migrations, auto_sync: false))
          migrator.up
          schema.database.columns(:typ_migrated).map { |column| {column.name, column.time_of_day?} }.should eq([
            {"id", false}, {"opens_at", true}, {"status", false}, {"closes_at", true}, {"seen_at", false},
          ])
          migrator.down
          schema.database.table?(:typ_migrated).should be_false
        ensure
          CQL::Migrator.migrations = original
        end
      end
    end
  end

  describe "on a live PostgreSQL" do
    it "creates, reads back and dumps times, zoned timestamps, enums and arrays" do
      require_postgres!
      schema = CQL::Schema.new(:typ_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP TABLE IF EXISTS typ_shops")
        schema.table :typ_shops do
          primary :id, Int64
          time :opens_at
          time :closes_at, precision: 0, null: true
          timestamptz :seen_at, precision: 3, null: true
          enum_column :status, values: ["draft", "live", "it's"], default: "draft"
          integer :scores, array: true, null: true
          text :tags, array: true, null: true
          decimal :prices, precision: 6, scale: 2, array: true, null: true
          timestamp :stamps, precision: 3, array: true, null: true
          json :payloads, array: true, null: true
          blob :files, array: true, null: true
          interval :waits, array: true, null: true
          varchar :codes20, size: 20, array: true, null: true
          time :slots, precision: 3, array: true, null: true
          timestamptz :zoned, array: true, null: true
        end
        schema.typ_shops.create!

        read = schema.database.columns(:typ_shops).map do |column|
          {column.name, column.type, column.array?, column.time_of_day?, column.precision, column.scale}
        end
        read.should eq([
          {"id", "Int64", false, false, nil, nil},
          {"opens_at", "Time::Span", false, true, nil, nil},
          {"closes_at", "Time::Span", false, true, 0, nil},
          {"seen_at", "Time", false, false, 3, nil},
          {"status", "String", false, false, nil, nil},
          {"scores", "Int32", true, false, nil, nil},
          {"tags", "String", true, false, nil, nil},
          {"prices", "BigDecimal", true, false, 6, 2},
          {"stamps", "Time", true, false, 3, nil},
          {"payloads", "JSON::Any", true, false, nil, nil},
          {"files", "Slice(UInt8)", true, false, nil, nil},
          {"waits", "Time::Span", true, false, nil, nil},
          {"codes20", "String", true, false, nil, nil},
          {"slots", "Time::Span", true, true, 3, nil},
          {"zoned", "Time", true, false, nil, nil},
        ])

        schema.insert.into(:typ_shops).values(opens_at: "09:30:00", status: "it's").commit
        expect_raises(Exception) { schema.insert.into(:typ_shops).values(opens_at: "09:30:00", status: "gone").commit }
        schema.exec("UPDATE typ_shops SET scores = '{1,2}', tags = '{a,b}'")
        # Compared as text. What a read gives depends on the driver (CQL's own: `Time::Span`), so only the match is checked.
        schema.query.from(:typ_shops).select(:id).where(opens_at: "09:30:00").all({id: Int64}).size.should eq(1)
        schema.query.from(:typ_shops).select(:id).where(opens_at: "09:31:00").all({id: Int64}).size.should eq(0)

        content = CQL::SchemaDump.new(schema).generate_schema_content(:TypLive, :typ_live)
        content.should contain("    time :opens_at\n    time :closes_at, null: true, precision: 0\n")
        content.should contain("    timestamp :seen_at, sql_type: :timestamptz, null: true, precision: 3\n")
        content.should contain("    integer :scores, null: true, array: true\n    text :tags, null: true, array: true\n")
        content.should contain("    decimal :prices, null: true, precision: 6, scale: 2, array: true\n")
        content.should contain("    timestamp :stamps, null: true, precision: 3, array: true\n")
        content.should contain(%(name: "chk_typ_shops_status_values"\n))
        content.should contain("    json :payloads, null: true, array: true\n    blob :files, null: true, array: true\n")
        content.should contain("    interval :waits, null: true, array: true\n    text :codes20, null: true, array: true\n")
        content.should contain("    time :slots, null: true, precision: 3, array: true\n")
        content.should contain("    timestamp :zoned, sql_type: :timestamptz, null: true, array: true\n")

        schema.alter :typ_shops do
          add_column :lunch_at, CQL::TimeOfDay, precision: 0
          add_column :codes, Int64, array: true
          add_column :checked_at, Time, zone: true
        end
        schema.database.columns(:typ_shops).last(3).map { |column| {column.name, column.array?, column.time_of_day?, column.sql_type} }.should eq([
          {"lunch_at", false, true, nil},
          {"codes", true, false, nil},
          {"checked_at", false, false, CQL::SQLType::Timestamptz},
        ])
      ensure
        schema.exec("DROP TABLE IF EXISTS typ_shops")
        schema.close
      end
    end
  end
end
