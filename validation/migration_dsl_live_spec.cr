require "spec"
require "sqlite3"
require "../src/cql/mysql"
require "../src/cql"
require "../src/cql/decimal"
require "../spec/support/migration_dsl_samples"

# Runs every sample of the migration DSL registry against a live server: the database must accept what CQL
# generates, or CQL must refuse the change with its unsupported-feature error before sending anything; a
# change that can be undone must leave the table as it found it once its inverse has run.
#
#   CQL_ENTERPRISE_DIALECT=mysql CQL_ENTERPRISE_URL=mysql://... crystal spec validation/migration_dsl_live_spec.cr
#
# The URL must name a disposable database: the spec drops its tables, views, enum types, the `audit` namespace,
# the pgcrypto extension and the migration ledger.
module MigrationDslLive
  ADAPTER = case ENV.fetch("CQL_ENTERPRISE_DIALECT")
            when "sqlite"    then CQL::Adapter::SQLite
            when "postgres"  then CQL::Adapter::Postgres
            when "mysql"     then CQL::Adapter::MySql
            when "cockroach" then CQL::Adapter::CockroachDB
            else                  raise "unknown CQL_ENTERPRISE_DIALECT"
            end
  URL = ENV.fetch("CQL_ENTERPRISE_URL")

  # What a sample's change needs to find in the database, made with the DSL itself.
  ALTER_SETUP = {
    "remove_index"                 => ->(t : CQL::AlterTable) { t.add_index(:name); nil },
    "rename_index"                 => ->(t : CQL::AlterTable) { t.add_index(:price, name: "idx_old"); nil },
    "remove_foreign_key"           => ->(t : CQL::AlterTable) { t.add_foreign_key(:owner_id, references: :dsl_owners); nil },
    "validate_foreign_key"         => ->(t : CQL::AlterTable) { t.add_foreign_key(:owner_id, references: :dsl_owners, validate: false); nil },
    "remove_check"                 => ->(t : CQL::AlterTable) { t.add_check("price > 0"); nil },
    "validate_check"               => ->(t : CQL::AlterTable) { t.add_check("price > 0", validate: false); nil },
    "remove_unique"                => ->(t : CQL::AlterTable) { t.add_unique([:name, :price]); nil },
    "remove_exclusion"             => ->(t : CQL::AlterTable) { t.add_exclusion("USING gist (price WITH =)"); nil },
    "remove_timestamps"            => ->(t : CQL::AlterTable) { t.add_timestamps; nil },
    "remove_reference_column"      => ->(t : CQL::AlterTable) { t.add_reference_column(:keeper_id, references: :dsl_owners); nil },
    "remove_polymorphic_reference" => ->(t : CQL::AlterTable) { t.add_index([:target_type, :target_id]); nil },
  }

  # Samples whose call is adjusted to what the setup made (the shared sample targets the fixture of the
  # generated-SQL spec).
  ALTER_OVERRIDE = {
    "remove_reference_column" => ->(t : CQL::AlterTable) { t.remove_reference_column(:keeper_id, references: :dsl_owners); nil },
  }

  OBJECT_SETUP = {
    "drop_view"                 => ->(o : MigrationDslSpec::Objects) { o.create_view(:active, "SELECT 1") },
    "refresh_materialized_view" => ->(o : MigrationDslSpec::Objects) { o.create_materialized_view(:totals, "SELECT 1") },
    "drop_materialized_view"    => ->(o : MigrationDslSpec::Objects) { o.create_materialized_view(:totals, "SELECT 1") },
    "drop_enum"                 => ->(o : MigrationDslSpec::Objects) { o.create_enum(:mood, %w[sad happy]) },
    "add_enum_value"            => ->(o : MigrationDslSpec::Objects) { o.create_enum(:mood, %w[sad happy]) },
    "rename_enum_value"         => ->(o : MigrationDslSpec::Objects) { o.create_enum(:mood, %w[sad happy]) },
    "disable_extension"         => ->(o : MigrationDslSpec::Objects) { o.enable_extension("pgcrypto") },
    "drop_schema"               => ->(o : MigrationDslSpec::Objects) { o.create_schema(:audit) },
  }

  # The verbs CQL refuses on each dialect, before sending anything (each raises the dialect's named error).
  REFUSED = case ADAPTER
            when .my_sql?
              %w[add_check remove_check validate_check validate_foreign_key add_exclusion remove_exclusion
                create_materialized_view refresh_materialized_view drop_materialized_view create_enum drop_enum
                add_enum_value rename_enum_value enable_extension disable_extension create_schema drop_schema]
            when .cockroach_db?
              %w[add_exclusion remove_exclusion enable_extension disable_extension]
            when .sq_lite?
              %w[add_check remove_check validate_check add_unique remove_unique add_foreign_key foreign_key
                remove_foreign_key validate_foreign_key add_reference_column remove_reference_column add_exclusion
                remove_exclusion add_timestamps remove_timestamps change_column change_default change_null
                rename_index create_materialized_view refresh_materialized_view drop_materialized_view create_enum
                drop_enum add_enum_value rename_enum_value enable_extension disable_extension create_schema
                drop_schema]
            else
              [] of String
            end

  # Changes that leave no trace a server reports: SQLite keeps no comments.
  SILENT = ADAPTER.sq_lite? ? %w[change_comment change_table_comment] : [] of String

  # MySQL creates an index named after a foreign key it adds, and DROP FOREIGN KEY leaves it: undoing these
  # leaves that index behind. CQL cannot drop it safely (the key may have reused an index of the user's).
  LEFTOVER_INDEXES = ADAPTER.my_sql? ? {"add_foreign_key" => ["fk_dsl_items_owner_id"], "foreign_key" => ["fk_dsl_items_owner_id"]} : {} of String => Array(String)

  # Statements that clear what a sample may have left; each may fail where it means nothing.
  RESET = [
    "DROP TABLE IF EXISTS dsl_things", "DROP TABLE IF EXISTS dsl_items", "DROP TABLE IF EXISTS dsl_owners",
    "DROP VIEW IF EXISTS active", "DROP MATERIALIZED VIEW IF EXISTS totals", "DROP TYPE IF EXISTS mood",
    "DROP SCHEMA IF EXISTS audit", "DROP EXTENSION IF EXISTS pgcrypto",
  ]

  def self.reset : Nil
    schema = CQL::Schema.new(:dsl_live_reset, URL, ADAPTER)
    RESET.each do |sql|
      schema.exec(sql)
    rescue
      nil
    end
  ensure
    schema.try(&.close)
  end

  # The tables of the generated-SQL spec without its indexes and constraints: a sample's setup makes what it needs.
  def self.schema : CQL::Schema
    reset
    schema = CQL::Schema.new(:dsl_live, URL, ADAPTER)
    schema.table :dsl_owners do
      primary :id, Int64
    end
    schema.table :dsl_items do
      primary :id, Int64
      text :name
      integer :price, default: 1
      integer :legacy, null: true
      bigint :owner_id, null: true
      bigint :target_id, null: true
      varchar :target_type, null: true
    end
    schema.dsl_owners.create!
    # An exclusion over an integer column needs the btree operator classes for gist (PostgreSQL only).
    begin
      schema.exec("CREATE EXTENSION IF NOT EXISTS btree_gist") if ADAPTER.postgres?
    rescue
      nil
    end
    schema.dsl_items.create!
    schema
  end

  # The table as read back, in an order that does not depend on when each column or index was added.
  def self.shape(schema : CQL::Schema) : CQL::Database::Table
    table = schema.database.table(:dsl_items)
    table.columns = table.columns.sort_by(&.name)
    table.indexes = table.indexes.sort_by(&.name)
    table.foreign_keys = table.foreign_keys.sort_by(&.columns)
    table.checks = table.checks.sort_by(&.condition)
    table.unique_constraints = table.unique_constraints.sort_by(&.columns)
    table
  end

  def self.run(statements : Array(String), schema : CQL::Schema) : Nil
    statements.each { |sql| schema.exec(sql) }
  end

  def self.objects(call : MigrationDslSpec::Objects -> Nil) : Expression::DatabaseAction
    objects = MigrationDslSpec::Objects.new
    call.call(objects)
    objects.actions.first
  end

  # Runs the setup and the change of *verb*. A change the dialect cannot make must be refused by CQL, with its
  # unsupported-feature error, before anything is sent: true when it was, and *verb* is listed in `REFUSED`.
  # A listed verb that runs, or an unlisted one that is refused, fails.
  def self.refusal(verb : String, &) : Bool
    yield
    fail "#{verb} ran on #{ADAPTER}, but REFUSED lists it: take it off the list" if REFUSED.includes?(verb)
    false
  rescue error : CQL::DialectError
    raise error unless REFUSED.includes?(verb)
    true
  end
end

describe "the migration DSL, live on #{MigrationDslLive::ADAPTER}" do
  after_all { MigrationDslLive.reset }

  MigrationDslSpec::ALTER.each do |verb, sample|
    it "runs #{verb} and, where it can, undoes it" do
      schema = MigrationDslLive.schema
      begin
        captured = nil.as(CQL::AlterTable?)
        before = MigrationDslLive.shape(schema)
        refused = MigrationDslLive.refusal(verb) do
          MigrationDslLive::ALTER_SETUP[verb]?.try { |setup| schema.alter_with(:dsl_items) { |alter| setup.call(alter) } }
          before = MigrationDslLive.shape(schema)
          change = MigrationDslLive::ALTER_OVERRIDE[verb]? || sample.call
          schema.alter_with(:dsl_items) do |alter|
            captured = alter
            change.call(alter)
          end
        end
        next if refused

        # The change must show in the database (a validation shows too: the constraint is no longer NOT VALID).
        if verb == "rename_table"
          schema.database.table?(:dsl_items).should be_false
          schema.database.table?(:dsl_things).should be_true
        elsif MigrationDslLive::SILENT.includes?(verb)
          MigrationDslLive.shape(schema).should eq(before)
        elsif !sample.undo.nothing?
          MigrationDslLive.shape(schema).should_not eq(before)
        end
        next unless sample.undo.reverses?

        MigrationDslLive.run(captured.not_nil!.inverse_statements(schema.new_generator), schema)
        after = MigrationDslLive.shape(schema)
        leftover = after.indexes.map(&.name) - before.indexes.map(&.name)
        leftover.should eq(MigrationDslLive::LEFTOVER_INDEXES.fetch(verb, [] of String))
        after.indexes = after.indexes.reject(&.name.in?(leftover))
        after.should eq(before)
      ensure
        schema.close
      end
    end
  end

  MigrationDslSpec::OBJECTS.each do |verb, sample|
    it "runs #{verb} and, where it can, undoes it" do
      schema = MigrationDslLive.schema
      begin
        node = MigrationDslLive.objects(sample.call)
        refused = MigrationDslLive.refusal(verb) do
          MigrationDslLive::OBJECT_SETUP[verb]?.try do |setup|
            schema.exec(MigrationDslLive.objects(setup).accept(schema.new_generator))
          end
          schema.exec(node.accept(schema.new_generator))
        end
        next if refused
        next unless sample.undo.reverses?

        schema.exec(node.inverse.not_nil!.accept(schema.new_generator))
      ensure
        schema.close
      end
    end
  end

  it "refuses exactly the changes listed for #{MigrationDslLive::ADAPTER}" do
    known = MigrationDslSpec::ALTER.keys + MigrationDslSpec::OBJECTS.keys
    (MigrationDslLive::REFUSED - known).should be_empty
  end
end

LIVE_DB = CQL::Schema.new(:dsl_live_models, MigrationDslLive::URL, MigrationDslLive::ADAPTER)

# Not `CQL::Migration(V)` subclasses, which would join the global list of every migration.
class LiveCreateOrders < CQL::BaseMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :live_orders do
      primary :id, Int64
      varchar :title, size: 100
      decimal :total, precision: 12, scale: 2
      integer :quantity, default: 1
      integer :doubled, generated: "quantity * 2"
      timestamps
    end
    add_index :live_orders, :title, unique: true
  end
end

class LiveChangeOrders < CQL::BaseMigration
  def self.version : Int64
    2_i64
  end

  def change
    change_table :live_orders do
      add_column :note, String, null: true
      rename_column :title, :headline
    end
    reversible do |dir|
      dir.up { execute "UPDATE live_orders SET quantity = quantity" }
      dir.down { }
    end
  end
end

class LiveOrder
  include CQL::ActiveRecord::Model(Int64)
  db_context LIVE_DB, :live_orders

  property id : Int64?
  property headline : String
  property total : BigDecimal
  property quantity : Int32 = 1
  property doubled : Int32?
  property note : String?
  property created_at : Time?
  property updated_at : Time?

  def initialize(@headline : String, @total : BigDecimal, @quantity : Int32 = 1)
  end
end

describe "a change migration, live on #{MigrationDslLive::ADAPTER}" do
  it "migrates up, keeps exact decimals and computed columns through a model, and migrates down" do
    MigrationDslLive.reset
    LIVE_DB.exec("DROP TABLE IF EXISTS live_orders") rescue nil
    LIVE_DB.exec("DROP TABLE IF EXISTS cql_schema_migrations") rescue nil
    original = CQL::Migrator.migrations
    begin
      CQL::Migrator.migrations = [LiveCreateOrders, LiveChangeOrders].map(&.as(CQL::BaseMigration.class))
      migrator = CQL::Migrator.new(LIVE_DB, CQL::MigratorConfig.new(auto_sync: false, verbose: false, output: IO::Memory.new))
      migrator.up
      migrator.pending?.should be_false
      LIVE_DB.database.columns(:live_orders).map(&.name).should contain("headline")

      total = BigDecimal.new("1234567890.12")
      order = LiveOrder.new("first", total, quantity: 3)
      order.save!
      order.reload!.doubled.should eq(6)
      found = LiveOrder.find!(order.id.not_nil!)
      found.total.should eq(total)
      found.doubled.should eq(6)

      migrator.down
      LIVE_DB.database.table?(:live_orders).should be_false
      migrator.applied_migrations.should be_empty
    ensure
      CQL::Migrator.migrations = original
      LIVE_DB.exec("DROP TABLE IF EXISTS live_orders") rescue nil
    end
  end

  it "goes on from a recorded migration with another migrator, which reads the ledger the first one wrote" do
    MigrationDslLive.reset
    LIVE_DB.exec("DROP TABLE IF EXISTS live_orders") rescue nil
    LIVE_DB.exec("DROP TABLE IF EXISTS cql_schema_migrations") rescue nil
    original = CQL::Migrator.migrations
    migrator = -> { CQL::Migrator.new(LIVE_DB, CQL::MigratorConfig.new(auto_sync: false, verbose: false, output: IO::Memory.new)) }
    begin
      CQL::Migrator.migrations = [LiveCreateOrders, LiveChangeOrders].map(&.as(CQL::BaseMigration.class))
      migrator.call.up(1)
      migrator.call.up
      migrator.call.applied_migrations.size.should eq(2)
      migrator.call.rollback(1)
      migrator.call.applied_migrations.map(&.version).should eq([LiveCreateOrders.version])
      migrator.call.down
      migrator.call.applied_migrations.should be_empty
    ensure
      CQL::Migrator.migrations = original
      LIVE_DB.exec("DROP TABLE IF EXISTS live_orders") rescue nil
    end
  end

  it "dumps a long text and a sized string with their types (MySQL, where a String is VARCHAR(255))" do
    pending!("MySQL only") unless MigrationDslLive::ADAPTER.my_sql?
    LIVE_DB.exec("DROP TABLE IF EXISTS live_texts, live_codes")
    begin
      LIVE_DB.exec("CREATE TABLE live_texts (id BIGINT PRIMARY KEY AUTO_INCREMENT, title VARCHAR(255) NOT NULL, " \
                   "body TEXT NOT NULL, summary VARCHAR(1000), page LONGTEXT, motto TEXT DEFAULT ('hi'))")
      LIVE_DB.exec("CREATE TABLE live_codes (code VARCHAR(500) PRIMARY KEY)")
      content = CQL::SchemaDump.open(LIVE_DB, &.generate_schema_content(:Texts, :texts))
      content.should contain("    text :title\n")
      content.should contain("    text :body, sql_type: :text\n")
      content.should contain("    text :summary, null: true, size: 1000\n")
      content.should contain("    text :page, sql_type: :text, null: true\n")
      content.should contain(%(    # column "page" is LONGTEXT in the database and is written as TEXT))
      content.should contain("    text :motto, sql_type: :text, null: true\n")
      content.should contain(%(    # the default of the text column "motto" is not kept))
      content.should contain(%(    # the length of the primary key "code" is not kept (500)))
      LIVE_DB.database.columns(:live_texts).map(&.size).should eq([nil, nil, nil, 1000, nil, nil])
    ensure
      LIVE_DB.exec("DROP TABLE IF EXISTS live_texts, live_codes")
    end
  end

  it "dumps a key as auto-incremented only when it is (MySQL)" do
    pending!("MySQL only") unless MigrationDslLive::ADAPTER.my_sql?
    tables = %w[live_named_keys live_plain_keys live_counted_keys]
    LIVE_DB.exec("DROP TABLE IF EXISTS #{tables.join(", ")}")
    begin
      LIVE_DB.exec("CREATE TABLE live_named_keys (code VARCHAR(255) PRIMARY KEY)")
      LIVE_DB.exec("CREATE TABLE live_plain_keys (id BIGINT PRIMARY KEY)")
      LIVE_DB.exec("CREATE TABLE live_counted_keys (id BIGINT PRIMARY KEY AUTO_INCREMENT)")
      content = CQL::SchemaDump.open(LIVE_DB, &.generate_schema_content(:Keys, :keys))
      content.should contain("    primary :code, String, auto_increment: false\n")
      content.should contain("    primary :id, Int64, auto_increment: false\n")
      content.should contain("    primary :id, Int64\n")
      tables.map { |name| LIVE_DB.database.columns(name).first.auto_increment? }.should eq([false, false, true])
    ensure
      LIVE_DB.exec("DROP TABLE IF EXISTS #{tables.join(", ")}")
    end
  end

  it "reads a generated column's expression as SQL that builds the column again (MySQL)" do
    pending!("MySQL only") unless MigrationDslLive::ADAPTER.my_sql?
    LIVE_DB.exec("DROP TABLE IF EXISTS live_names, live_names_again")
    begin
      LIVE_DB.exec(<<-'SQL')
        CREATE TABLE live_names (id BIGINT PRIMARY KEY AUTO_INCREMENT, name VARCHAR(50),
          spaced VARCHAR(255) GENERATED ALWAYS AS (concat(name, ' ', name)) STORED,
          quoted VARCHAR(255) GENERATED ALWAYS AS (concat(name, 'it''s c:\\new\n"é" #{x}')) VIRTUAL)
        SQL
      read = LIVE_DB.database.columns(:live_names).compact_map(&.generated)
      read.size.should eq(2)
      LIVE_DB.exec("CREATE TABLE live_names_again (id BIGINT PRIMARY KEY AUTO_INCREMENT, name VARCHAR(50), " \
                   "spaced VARCHAR(255) GENERATED ALWAYS AS (#{read[0]}) STORED, " \
                   "quoted VARCHAR(255) GENERATED ALWAYS AS (#{read[1]}) VIRTUAL)")
      LIVE_DB.exec("INSERT INTO live_names_again (name) VALUES ('a')")
      LIVE_DB.exec_query(&.query_one("SELECT spaced, quoted FROM live_names_again", as: {String, String}))
        .should eq({"a a", %q(ait's c:\new) + "\n" + %q("é" #{x})})
      LIVE_DB.database.columns(:live_names_again).compact_map(&.generated).should eq(read)
    ensure
      LIVE_DB.exec("DROP TABLE IF EXISTS live_names, live_names_again")
    end
  end
end
