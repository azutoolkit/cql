require "../spec_helper"

describe "native SQL type declarations" do
  it "keeps defaults compatible and makes native types explicit" do
    schema = CQL::Schema.define(:native_types, adapter: CQL::Adapter::Postgres) do
      table :native_types do
        primary :id, UUID
        text :legacy
        text :body, sql_type: :text
        timestamp :legacy_time
        timestamp :observed_at, sql_type: :timestamptz
      end
    end
    sql = schema.native_types.create_sql
    sql.should contain("id UUID PRIMARY KEY")
    sql.should contain("legacy VARCHAR")
    sql.should contain("body TEXT")
    sql.should contain("legacy_time TIMESTAMP")
    sql.should contain("observed_at TIMESTAMPTZ")
    expect_raises(ArgumentError, "auto increment") { schema.native_types.primary(:bad, UUID, auto_increment: true) }
  end

  it "rejects incompatible types and unsupported time-zone storage" do
    schema = CQL::Schema.define(:native_bad, adapter: CQL::Adapter::SQLite) do
      table :native_bad do
        column :bad, Int64, sql_type: :text
      end
    end
    expect_raises(ArgumentError, "requires String") { schema.native_bad.create_sql }
    schema.table :native_bad do
      timestamp :bad, sql_type: :timestamptz
    end
    expect_raises(CQL::Error, "requires PostgreSQL") { schema.native_bad.create_sql }
  end

  # `CQL::Date` is `Time`, so naming it in `add_column` declares a timestamp: `sql_type: :date` says which is meant.
  describe "sql_type: :date" do
    it "adds, changes and removes a date column in schema.alter, and reverses each" do
      schema = CQL::Schema.define(:native_date_alter, adapter: CQL::Adapter::Postgres) do
        table :native_bills do
          primary :id, Int64
          timestamp :paid_at, null: true
        end
      end
      generator = schema.new_generator
      added = CQL::AlterTable.new(schema.native_bills, schema)
      added.add_column :due_on, CQL::Date, sql_type: :date, null: false, default: "2026-01-31", index: true
      added.change_column :paid_at, Time, sql_type: :date, from: Time
      added.statements(generator).should eq([
        "ALTER TABLE native_bills ADD COLUMN due_on DATE DEFAULT '2026-01-31' NOT NULL",
        "CREATE INDEX idx_native_bills_due_on ON native_bills (due_on)",
        "ALTER TABLE native_bills ALTER COLUMN paid_at TYPE DATE",
      ])
      added.inverse_statements(generator).first.should eq("ALTER TABLE native_bills ALTER COLUMN paid_at TYPE TIMESTAMP")

      back = CQL::AlterTable.new(schema.native_bills, schema)
      back.change_column :paid_at, Time, from: Time, from_sql_type: :date
      back.remove_column :due_on, Time, sql_type: :date
      back.statements(generator).first.should eq("ALTER TABLE native_bills ALTER COLUMN paid_at TYPE TIMESTAMP")
      back.inverse_statements(generator).should eq([
        "ALTER TABLE native_bills ADD COLUMN due_on DATE",
        "ALTER TABLE native_bills ALTER COLUMN paid_at TYPE DATE",
      ])
    end

    it "declares DATE on every database, as Table#date does" do
      {CQL::Adapter::SQLite, CQL::Adapter::Postgres, CQL::Adapter::MySql, CQL::Adapter::CockroachDB}.each do |adapter|
        schema = CQL::Schema.define(:"native_date_#{adapter}", adapter: adapter) do
          table(:native_by_type) { column :due_on, Time, sql_type: :date }
          table(:native_by_name) { date :due_on }
        end
        schema.native_by_type.create_sql.should eq(schema.native_by_name.create_sql.gsub("native_by_name", "native_by_type"))
        schema.native_by_type.create_sql.should contain("due_on DATE")
      end
    end

    it "refuses to make a date of a column that defaults to the current time" do
      schema = CQL::Schema.define(:native_date_default, adapter: CQL::Adapter::MySql) do
        table :native_events do
          timestamp :seen_at, default: "CURRENT_TIMESTAMP"
          timestamp :read_at, precision: 3, null: true
        end
      end
      alter = CQL::AlterTable.new(schema.native_events, schema)
      expect_raises(ArgumentError, "seen_at defaults to the current time, which a date column cannot") do
        alter.change_column :seen_at, Time, sql_type: :date
      end
      alter.change_default :seen_at, to: nil
      alter.change_column :seen_at, Time, sql_type: :date
      alter.change_column :read_at, Time, sql_type: :date # its precision goes with the timestamp
      alter.statements(schema.new_generator).last(2).should eq([
        "ALTER TABLE native_events MODIFY COLUMN seen_at DATE NOT NULL",
        "ALTER TABLE native_events MODIFY COLUMN read_at DATE",
      ])
    end

    it "quotes a default, takes no timestamp option, and refuses another type" do
      schema = CQL::Schema.define(:native_date_options, adapter: CQL::Adapter::Postgres) do
        table(:native_days) { column :day, Time, sql_type: :date, default: "CURRENT_TIMESTAMP" }
        table(:native_text_day) { column :day, String, sql_type: :date }
      end
      schema.native_days.create_sql.should contain("'CURRENT_TIMESTAMP'")
      expect_raises(ArgumentError, "sql_type: :date requires Time") { schema.native_text_day.create_sql }
      alter = CQL::AlterTable.new(schema.native_days, schema)
      expect_raises(ArgumentError, "applies to timestamp columns, and due_on is a date") do
        alter.add_column :due_on, Time, sql_type: :date, precision: 3
      end
      expect_raises(ArgumentError, "applies to timestamp columns, and due_on is a date") do
        alter.add_column :due_on, Time, sql_type: :date, zone: true
      end
    end
  end
end
