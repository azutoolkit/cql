require "../spec_helper"

abstract class GeneratedColumnsSpecMigration < CQL::BaseMigration
end

class GeneratedColumnsSpecCreate < GeneratedColumnsSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :gen_lines do
      primary :id, Int64
      integer :price
      integer :quantity
      integer :total, generated: "price * quantity"
    end
  end
end

class GeneratedColumnsSpecAdd < GeneratedColumnsSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    add_column :gen_lines, :twice, Int32, generated: "price * 2", stored: GeneratedColumnsSpec.added_stored
  end
end

module GeneratedColumnsSpec
  class_property added_stored : Bool = false

  SQLITE_URL = "sqlite3://%3Amemory%3A?initial_pool_size=0"

  def self.schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
    case adapter
    in .sq_lite?
      # A file of its own: the in-memory URL names a file in the working directory once something is written.
      CQL::Schema.new(name, "sqlite3://#{File.tempname("cql_generated", ".db")}", adapter)
    in .my_sql?
      CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter, source: CQL::DatabaseSource.new(DB.open(SQLITE_URL)))
    in .postgres?, .cockroach_db?
      CQL::Schema.new(name, "postgres://localhost:1/none?initial_pool_size=0", adapter)
    end
  end

  def self.lines(schema : CQL::Schema, stored : Bool = true) : CQL::Table
    schema.table :gen_lines do
      primary :id, Int64
      integer :price
      integer :quantity
      integer :total, generated: "price * quantity", stored: stored
    end
  end

  def self.with_migrations(schema : CQL::Schema, migrations : Array(CQL::BaseMigration.class), &)
    original = CQL::Migrator.migrations
    begin
      CQL::Migrator.migrations = migrations
      yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :gen_migrations, auto_sync: false))
    ensure
      CQL::Migrator.migrations = original
    end
  end
end

GENERATED_MODEL_URL = "sqlite3://#{File.tempname("cql_generated", ".db")}"
GENERATED_MODEL_DB  = CQL::Schema.new(:gen_model_db, GENERATED_MODEL_URL, CQL::Adapter::SQLite)

GENERATED_MODEL_DB.table :gen_model_lines do
  primary :id, Int64
  integer :price
  integer :quantity
  integer :total, generated: "price * quantity"
end

# The model leaves the generated column out: it writes what it maps.
class GeneratedColumnsSpecLine
  include CQL::ActiveRecord::Model(Int64)
  db_context GENERATED_MODEL_DB, :gen_model_lines

  property id : Int64?
  property price : Int32
  property quantity : Int32

  def initialize(@price : Int32, @quantity : Int32)
  end
end

# These models map the generated column: they read it, and never write it.
class GeneratedColumnsSpecMappedLine
  include CQL::ActiveRecord::Model(Int64)
  db_context GENERATED_MODEL_DB, :gen_model_lines

  property id : Int64?
  property price : Int32
  property quantity : Int32
  property total : Int32?

  def initialize(@price : Int32, @quantity : Int32, @total : Int32? = nil)
  end
end

class GeneratedColumnsSpecTrackedLine
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context GENERATED_MODEL_DB, :gen_model_lines

  # Defaults: DirtyTracking's DB::Serializable initializer sets no field itself
  property id : Int64?
  property price : Int32 = 0
  property quantity : Int32 = 0
  property total : Int32? = nil

  def initialize(@price : Int32, @quantity : Int32, @total : Int32? = nil)
  end
end

GENERATED_MODEL_DB.table :gen_locked_lines do
  primary :id, Int64
  integer :price
  integer :total, generated: "price * 2"
  lock_version :version
end

class GeneratedColumnsSpecLockedLine
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::OptimisticLocking
  db_context GENERATED_MODEL_DB, :gen_locked_lines

  property id : Int64?
  property price : Int32
  property total : Int32?
  property version : Int32 = 1

  def initialize(@price : Int32)
  end

  optimistic_locking version_column: :version
end

# PostgreSQL when a server answers; the example goes pending otherwise and the schema is never used.
GENERATED_PG_MODEL_DB = if postgres_available?
                          CQL::Schema.new(:gen_model_pg, postgres_database_url, CQL::Adapter::Postgres)
                        else
                          CQL::Schema.new(:gen_model_pg, "sqlite3://#{File.tempname("cql_generated", ".db")}", CQL::Adapter::SQLite)
                        end

GENERATED_PG_MODEL_DB.table :gen_pg_model_lines do
  primary :id, Int64
  integer :price
  integer :quantity
  integer :total, generated: "price * quantity"
end

class GeneratedColumnsSpecPgLine
  include CQL::ActiveRecord::Model(Int64)
  db_context GENERATED_PG_MODEL_DB, :gen_pg_model_lines

  property id : Int64?
  property price : Int32
  property quantity : Int32
  property total : Int32?

  def initialize(@price : Int32, @quantity : Int32)
  end
end

describe "generated columns" do
  describe "under a model that maps the column" do
    before_each do
      GENERATED_MODEL_DB.exec("DROP TABLE IF EXISTS gen_model_lines")
      GENERATED_MODEL_DB.gen_model_lines.create!
    end

    after_each { GENERATED_MODEL_DB.exec("DROP TABLE IF EXISTS gen_model_lines") }

    it "saves and updates without writing the column, and reads what the database computed" do
      line = GeneratedColumnsSpecMappedLine.new(3, 4)
      line.save!
      line.total.should be_nil
      line.reload!.total.should eq(12)

      line.quantity = 5
      line.save!
      GeneratedColumnsSpecMappedLine.find!(line.id!).total.should eq(15)
      GeneratedColumnsSpecMappedLine.where(total: 15).count.should eq(1)
    end

    it "leaves a value the record holds for the column out of the statement" do
      line = GeneratedColumnsSpecMappedLine.new(3, 4, total: 99)
      line.save!
      line.price = 2
      line.save!
      GeneratedColumnsSpecMappedLine.find!(line.id!).total.should eq(8)
    end

    it "sends only the other changed columns under dirty tracking" do
      line = GeneratedColumnsSpecTrackedLine.new(3, 4)
      line.save!
      line.price = 5
      line.total = 99
      line.save!
      GeneratedColumnsSpecTrackedLine.find!(line.id!).total.should eq(20)
    end

    it "refuses a statement that names the column to write" do
      message = "total is a generated column: the database computes it as price * quantity, so it is not written"
      expect_raises(ArgumentError, message) { GeneratedColumnsSpecMappedLine.create!(price: 1, quantity: 1, total: 5) }
      line = GeneratedColumnsSpecMappedLine.new(3, 4)
      line.save!
      expect_raises(ArgumentError, message) { GeneratedColumnsSpecMappedLine.update!(line.id!, total: 5) }
      expect_raises(ArgumentError, message) { GENERATED_MODEL_DB.update.table(:gen_model_lines).set(total: 1).to_sql }
      expect_raises(ArgumentError, message) { GENERATED_MODEL_DB.insert.into(:gen_model_lines).values(total: 1).to_sql }
      GeneratedColumnsSpecMappedLine.find!(line.id!).total.should eq(12)
    end

    it "refuses the column in a bulk insert and in what a conflict refreshes, leaving the builder unchanged" do
      message = "total is a generated column"
      expect_raises(ArgumentError, message) { GeneratedColumnsSpecMappedLine.insert_all([{price: 1, quantity: 1, total: 5}]) }
      GeneratedColumnsSpecMappedLine.count.should eq(0)
      insert = GENERATED_MODEL_DB.insert.into(:gen_model_lines).values(id: 1, price: 1, quantity: 1).on_conflict(:id)
      expect_raises(ArgumentError, message) { insert.do_update(:total) }

      update = GENERATED_MODEL_DB.update.table(:gen_model_lines)
      expect_raises(ArgumentError, message) { update.set(price: 2, total: 1) }
      update.set(quantity: 3).to_sql.first.should_not contain("price")
    end

    it "skips the column through an explicit binding too" do
      database = DB.open(GENERATED_MODEL_URL)
      bound = GeneratedColumnsSpecMappedLine.on(CQL::Binding.new(database))
      line = bound.create!(GeneratedColumnsSpecMappedLine.new(3, 4, total: 99))
      line.quantity = 5
      line.save!
      bound.find!(line.id!).total.should eq(15)
    ensure
      database.try(&.close)
    end

    it "updates under an optimistic lock" do
      GENERATED_MODEL_DB.exec("DROP TABLE IF EXISTS gen_locked_lines")
      GENERATED_MODEL_DB.gen_locked_lines.create!
      line = GeneratedColumnsSpecLockedLine.new(3)
      line.save!
      line = GeneratedColumnsSpecLockedLine.find!(line.id!)
      line.total.should eq(6)
      line.price = 4
      line.update!
      line.version.should eq(2)
      GeneratedColumnsSpecLockedLine.find!(line.id!).total.should eq(8)
    ensure
      GENERATED_MODEL_DB.exec("DROP TABLE IF EXISTS gen_locked_lines")
    end

    it "does the same on a live PostgreSQL" do
      require_postgres!
      GENERATED_PG_MODEL_DB.exec("DROP TABLE IF EXISTS gen_pg_model_lines")
      GENERATED_PG_MODEL_DB.gen_pg_model_lines.create!
      line = GeneratedColumnsSpecPgLine.new(3, 4)
      line.save!
      line.reload!.total.should eq(12)
      line.quantity = 5
      line.save!
      GeneratedColumnsSpecPgLine.find!(line.id!).total.should eq(15)
      GeneratedColumnsSpecPgLine.create!(price: 2, quantity: 2).total.should eq(4)
    ensure
      GENERATED_PG_MODEL_DB.exec("DROP TABLE IF EXISTS gen_pg_model_lines") if postgres_available?
    end
  end

  describe "under a model that does not map the column" do
    it "saves, updates and finds the record, and a query reads the computed value" do
      GENERATED_MODEL_DB.exec("DROP TABLE IF EXISTS gen_model_lines")
      GENERATED_MODEL_DB.gen_model_lines.create!
      line = GeneratedColumnsSpecLine.new(3, 4)
      line.save!
      total = -> { GENERATED_MODEL_DB.query.from(:gen_model_lines).select(:total, :id).all({Int32, Int64}).map(&.first) }
      total.call.should eq([12])

      line.quantity = 5
      line.save!
      total.call.should eq([15])
      GeneratedColumnsSpecLine.find!(line.id!).quantity.should eq(5)
      GeneratedColumnsSpecLine.where({:total => 15}).count.should eq(1) # not mapped: the Hash form
    ensure
      GENERATED_MODEL_DB.exec("DROP TABLE IF EXISTS gen_model_lines")
    end
  end

  describe "in a table" do
    it "writes the expression after the type, stored or virtual" do
      {CQL::Adapter::SQLite, CQL::Adapter::MySql}.each do |adapter|
        schema = GeneratedColumnsSpec.schema(adapter, adapter.sq_lite? ? :gen_sqlite_sql : :gen_mysql_sql)
        GeneratedColumnsSpec.lines(schema).create_sql
          .should contain("total #{adapter.sq_lite? ? "INTEGER" : "INT"} GENERATED ALWAYS AS (price * quantity) STORED NOT NULL")
        virtual = GeneratedColumnsSpec.schema(adapter, adapter.sq_lite? ? :gen_sqlite_virtual : :gen_mysql_virtual)
        GeneratedColumnsSpec.lines(virtual, stored: false).create_sql
          .should contain("GENERATED ALWAYS AS (price * quantity) VIRTUAL NOT NULL")
      end
    end

    it "keeps the column in the row on PostgreSQL, and refuses a virtual one" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::Postgres, :gen_pg_sql)
      GeneratedColumnsSpec.lines(schema).create_sql
        .should contain("total INTEGER GENERATED ALWAYS AS (price * quantity) STORED NOT NULL")

      virtual = GeneratedColumnsSpec.schema(CQL::Adapter::Postgres, :gen_pg_virtual)
      expect_raises(CQL::DialectError, /virtual generated columns/) do
        GeneratedColumnsSpec.lines(virtual, stored: false).create_sql
      end
    end

    it "writes CockroachDB's computed column, stored or virtual" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::CockroachDB, :gen_crdb_sql)
      GeneratedColumnsSpec.lines(schema).create_sql.should contain("total INT4 AS (price * quantity) STORED NOT NULL")
      virtual = GeneratedColumnsSpec.schema(CQL::Adapter::CockroachDB, :gen_crdb_virtual)
      GeneratedColumnsSpec.lines(virtual, stored: false).create_sql.should contain("total INT4 AS (price * quantity) VIRTUAL NOT NULL")
    end

    it "takes the option on column and on the typed helpers, with their other options" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::Postgres, :gen_helpers)
      table = schema.table :gen_helpers do
        primary :id, Int64
        integer :price
        text :label, generated: "'#' || price", null: true, comment: "shown"
        decimal :net, precision: 10, scale: 2, generated: "price * 0.8"
        column :big, Int64, generated: "price * 1000", unique: true
      end
      sql = table.create_sql
      sql.should contain("label VARCHAR GENERATED ALWAYS AS ('#' || price) STORED,")
      sql.should contain("net NUMERIC(10, 2) GENERATED ALWAYS AS (price * 0.8) STORED NOT NULL")
      sql.should contain("big BIGINT GENERATED ALWAYS AS (price * 1000) STORED NOT NULL UNIQUE")
      table.columns[:label].generated.should eq("'#' || price")
      table.columns[:price].generated.should be_nil
    end

    it "writes the collation before the expression, and MySQL's comment after the whole definition" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::MySql, :gen_mysql_options)
      table = schema.table :gen_labels do
        primary :id, Int64
        text :name
        varchar :shout, generated: "upper(name)", collation: "utf8mb4_bin", unique: true, comment: "it's loud"
      end
      table.create_sql.should contain("GENERATED ALWAYS AS (upper(name)) STORED NOT NULL UNIQUE COMMENT 'it''s loud'")
      table.create_sql.should match(/shout VARCHAR\S* COLLATE utf8mb4_bin GENERATED ALWAYS AS/)
    ensure
      schema.try(&.close)
    end

    it "refuses an empty expression, and a default beside the expression" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::Postgres, :gen_refused)
      table = schema.table(:gen_refused) { primary :id, Int64 }
      expect_raises(ArgumentError, "generated: needs the expression total is computed from, and got an empty one") do
        table.integer :total, generated: " "
      end
      expect_raises(ArgumentError, "total takes default: or generated:, not both: the database computes a generated column") do
        table.integer :total, default: 0, generated: "1 + 1"
      end
    end
  end

  describe "in schema.alter" do
    it "adds and removes a generated column, each the other's inverse" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::Postgres, :gen_alter)
      GeneratedColumnsSpec.lines(schema)
      added = CQL::AlterTable.new(schema.tables[:gen_lines], schema)
      added.add_column :twice, Int32, generated: "price * 2"
      added.to_sql(schema.new_generator)
        .should eq("ALTER TABLE gen_lines ADD COLUMN twice INTEGER GENERATED ALWAYS AS (price * 2) STORED;\n")
      added.inverse_statements(schema.new_generator).should eq(["ALTER TABLE gen_lines DROP COLUMN twice"])

      removed = CQL::AlterTable.new(schema.tables[:gen_lines], schema)
      removed.remove_column :total, Int32, null: false, generated: "price * quantity"
      removed.inverse_statements(schema.new_generator)
        .should eq(["ALTER TABLE gen_lines ADD COLUMN total INTEGER GENERATED ALWAYS AS (price * quantity) STORED NOT NULL"])
    end

    it "adds a generated decimal and a generated time of day" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::Postgres, :gen_alter_kinds)
      GeneratedColumnsSpec.lines(schema)
      alter_table = CQL::AlterTable.new(schema.tables[:gen_lines], schema)
      alter_table.add_column :net, CQL::Decimal, precision: 10, scale: 2, generated: "price * 0.8"
      alter_table.add_column :noon, CQL::TimeOfDay, generated: "TIME '12:00'"
      sql = alter_table.to_sql(schema.new_generator)
      sql.should contain("ADD COLUMN net NUMERIC(10, 2) GENERATED ALWAYS AS (price * 0.8) STORED")
      sql.should contain("ADD COLUMN noon TIME GENERATED ALWAYS AS (TIME '12:00') STORED")
    end

    it "refuses to add a stored one on SQLite, which cannot fill it, and adds a virtual one" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::SQLite, :gen_alter_sqlite)
      GeneratedColumnsSpec.lines(schema)
      stored = CQL::AlterTable.new(schema.tables[:gen_lines], schema)
      stored.add_column :twice, Int32, generated: "price * 2"
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /adding a stored generated column to an existing table/) do
        stored.to_sql(schema.new_generator)
      end

      virtual = CQL::AlterTable.new(schema.tables[:gen_lines], schema)
      virtual.add_column :thrice, Int32, generated: "price * 3", stored: false
      virtual.to_sql(schema.new_generator)
        .should eq("ALTER TABLE gen_lines ADD COLUMN thrice INTEGER GENERATED ALWAYS AS (price * 3) VIRTUAL;\n")
    ensure
      schema.try(&.close)
    end

    it "changes the type alone on PostgreSQL, and keeps the expression in the declaration" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::Postgres, :gen_alter_change)
      GeneratedColumnsSpec.lines(schema)
      alter_table = CQL::AlterTable.new(schema.tables[:gen_lines], schema)
      alter_table.change_column :total, Int64
      alter_table.to_sql(schema.new_generator).should eq("ALTER TABLE gen_lines ALTER COLUMN total TYPE BIGINT;\n")
      schema.tables[:gen_lines].columns[:total].generated.should eq("price * quantity")
    end

    it "restates the expression where MySQL restates the column: a type change and a rename" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::MySql, :gen_alter_mysql)
      GeneratedColumnsSpec.lines(schema)
      changed = CQL::AlterTable.new(schema.tables[:gen_lines], schema)
      changed.change_column :total, Int64
      changed.to_sql(schema.new_generator)
        .should eq("ALTER TABLE gen_lines MODIFY COLUMN total BIGINT GENERATED ALWAYS AS (price * quantity) STORED NOT NULL;\n")

      renamed = CQL::AlterTable.new(schema.tables[:gen_lines], schema)
      renamed.rename_column :total, :amount
      renamed.to_sql(schema.new_generator)
        .should eq("ALTER TABLE gen_lines CHANGE total amount BIGINT GENERATED ALWAYS AS (price * quantity) STORED NOT NULL;\n")
    ensure
      schema.try(&.close)
    end

    it "refuses stored: without an expression" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::Postgres, :gen_alter_stored)
      GeneratedColumnsSpec.lines(schema)
      alter_table = CQL::AlterTable.new(schema.tables[:gen_lines], schema)
      expect_raises(ArgumentError, "stored: belongs to generated:, and twice has no expression") do
        alter_table.add_column :twice, Int32, stored: false
      end
      expect_raises(ArgumentError, "stored: belongs to generated:, and net has no expression") do
        alter_table.remove_column :net, CQL::Decimal, stored: false
      end
    end
  end

  describe "what the inspectors read" do
    it "finds a column's expression in a SQLite CREATE TABLE statement" do
      sql = <<-SQL
        CREATE TABLE "t" (id INTEGER PRIMARY KEY, price INTEGER CHECK (price > 0), -- AS (nothing)
          total INTEGER GENERATED ALWAYS AS (price * (quantity + 1)) STORED NOT NULL,
          "label" TEXT AS ('a,b)' || id) VIRTUAL, note TEXT DEFAULT 'AS (x)')
        SQL
      table = CQL::SchemaDump::SqliteTableSql.new(sql)
      table.generated("total").should eq("price * (quantity + 1)")
      table.generated("label").should eq("'a,b)' || id")
      table.generated("price").should be_nil
      table.generated("note").should be_nil
      table.generated("missing").should be_nil
    end

    it "maps MySQL's rows to each column's expression and kind" do
      rows = [{"total", "(`price` * `quantity`)", "STORED GENERATED"}, {"label", "concat('#',`id`)", "VIRTUAL GENERATED"},
              {"plain", "", ""}, {"none", nil, nil}] of {String, String?, String?}
      CQL::SchemaDump::MysqlInspector.generated_columns(rows)
        .should eq({"total" => {"(`price` * `quantity`)", true}, "label" => {"concat('#',`id`)", false}})
    end

    it "reads a SQLite generated column named like the keyword, and one without a type" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::SQLite, :gen_awkward)
      begin
        schema.exec("DROP TABLE IF EXISTS gen_awkward")
        schema.exec("CREATE TABLE gen_awkward (id INTEGER PRIMARY KEY, a INTEGER, [as] INTEGER AS (a + 1), c AS (a), d GENERATED ALWAYS AS (a) STORED)")
        table = schema.database.table(:gen_awkward)
        table.columns.map { |column| {column.name, column.generated, column.stored?} }
          .should eq([{"id", nil, true}, {"a", nil, true}, {"as", "a + 1", false}, {"c", "a", false}, {"d", "a", true}])
        table.column(:d).try(&.type).should eq(table.column(:c).try(&.type))
        table.notes.should be_empty
      ensure
        schema.exec("DROP TABLE IF EXISTS gen_awkward")
        schema.close
      end
    end
  end

  describe "on a live SQLite" do
    it "computes the values, reads the columns back and dumps them as declared" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::SQLite, :gen_live_sqlite)
      begin
        schema.exec("DROP TABLE IF EXISTS gen_lines")
        schema.table :gen_lines do
          primary :id, Int64
          integer :price
          integer :quantity
          integer :total, generated: "price * quantity"
          text :label, generated: "'#' || price", stored: false, null: true
        end
        schema.gen_lines.create!
        schema.insert.into(:gen_lines).values(price: 3, quantity: 4).commit
        schema.query.from(:gen_lines).select(:total, :label).all({Int32, String}).should eq([{12, "#3"}])
        schema.update.table(:gen_lines).set(quantity: 5).commit
        schema.query.from(:gen_lines).select(:total, :quantity).where(total: 15).all({Int32, Int32}).should eq([{15, 5}])

        columns = schema.database.columns(:gen_lines).to_h { |column| {column.name, column} }
        columns.keys.should eq(%w[id price quantity total label])
        columns["total"].generated.should eq("price * quantity")
        columns["total"].stored?.should be_true
        columns["total"].type.should eq("Int32")
        columns["label"].generated.should eq("'#' || price")
        columns["label"].stored?.should be_false
        columns["price"].generated.should be_nil

        content = CQL::SchemaDump.new(schema).generate_schema_content(:AppSchema, :app_schema)
        content.should contain(%(    integer :total, generated: "price * quantity"\n))
        content.should contain(%(    text :label, null: true, generated: "'#' || price", stored: false\n))
      ensure
        schema.close
      end
    end

    it "creates and adds generated columns in a migration, and takes them away going down" do
      schema = GeneratedColumnsSpec.schema(CQL::Adapter::SQLite, :gen_live_migration)
      begin
        schema.exec("DROP TABLE IF EXISTS gen_lines")
        schema.exec("DROP TABLE IF EXISTS gen_migrations")
        GeneratedColumnsSpec.added_stored = false
        migrations = [GeneratedColumnsSpecCreate.as(CQL::BaseMigration.class), GeneratedColumnsSpecAdd.as(CQL::BaseMigration.class)]
        GeneratedColumnsSpec.with_migrations(schema, migrations) do |migrator|
          migrator.up
          schema.database.table(:gen_lines).column(:twice).try(&.generated).should eq("price * 2")
          schema.database.table(:gen_lines).column(:total).try(&.generated).should eq("price * quantity")

          migrator.rollback(1)
          schema.database.column?(:gen_lines, :twice).should be_false
          migrator.down
          schema.database.table?(:gen_lines).should be_false
        end
      ensure
        schema.close
      end
    end
  end

  describe "on a live PostgreSQL" do
    it "computes the values, reads the columns back, dumps them, and reverses the migration" do
      require_postgres!
      schema = CQL::Schema.new(:gen_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP TABLE IF EXISTS gen_lines")
        schema.exec("DROP TABLE IF EXISTS gen_migrations")
        GeneratedColumnsSpec.added_stored = true
        migrations = [GeneratedColumnsSpecCreate.as(CQL::BaseMigration.class), GeneratedColumnsSpecAdd.as(CQL::BaseMigration.class)]
        GeneratedColumnsSpec.with_migrations(schema, migrations) do |migrator|
          migrator.up
          schema.insert.into(:gen_lines).values(price: 3, quantity: 4).commit
          schema.query.from(:gen_lines).select(:total, :twice).all({Int32, Int32}).should eq([{12, 6}])
          expect_raises(Exception, /total/) { schema.exec("INSERT INTO gen_lines (price, quantity, total) VALUES (1, 1, 5)") }

          columns = schema.database.columns(:gen_lines).to_h { |column| {column.name, column} }
          columns["total"].generated.should eq("(price * quantity)")
          columns["total"].stored?.should be_true
          columns["total"].default.should be_nil
          columns["twice"].generated.should eq("(price * 2)")
          columns["price"].generated.should be_nil

          content = CQL::SchemaDump.new(schema).generate_schema_content(:AppSchema, :app_schema)
          content.should contain(%(    integer :total, generated: "(price * quantity)"\n))
          content.should contain(%(    integer :twice, null: true, generated: "(price * 2)"\n))

          schema.exec("DELETE FROM gen_lines")
          migrator.rollback(1)
          schema.database.column?(:gen_lines, :twice).should be_false
          migrator.down
          schema.database.table?(:gen_lines).should be_false
        end
      ensure
        begin
          schema.exec("DROP TABLE IF EXISTS gen_lines")
          schema.exec("DROP TABLE IF EXISTS gen_migrations")
        ensure
          schema.close
        end
      end
    end
  end
end
