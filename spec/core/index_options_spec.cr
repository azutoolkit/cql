require "../spec_helper"

abstract class IndexSpecMigration < CQL::BaseMigration
end

class IndexSpecConcurrent < IndexSpecMigration
  disable_ddl_transaction!

  def self.version : Int64
    1_i64
  end

  def change
    add_index :ix_live, :email, unique: true, where: "deleted_at IS NULL", concurrently: true
  end
end

class IndexSpecInTransaction < IndexSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    add_index :ix_live, :name, concurrently: true
  end
end

class IndexSpecAfter < IndexSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    add_column :ix_live, :note, String, null: true
  end
end

private def index_schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
  schema = case adapter
           in .sq_lite?
             CQL::Schema.new(name, "sqlite3://%3Amemory%3A?initial_pool_size=0", adapter)
           in .my_sql?
             CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter,
               source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
           in .postgres?, .cockroach_db?
             CQL::Schema.new(name, "postgres://localhost:1/none?initial_pool_size=0", adapter)
           end
  schema.table :ix_users do
    primary :id, Int64
    text :email
    text :name
    timestamp :deleted_at, null: true
  end
  schema
end

private def index_alter(schema : CQL::Schema, &) : CQL::AlterTable
  alter_table = CQL::AlterTable.new(schema.tables[:ix_users], schema)
  with alter_table yield
  alter_table
end

private def with_index_sqlite(name : Symbol, &)
  db_file = File.join(Dir.tempdir, "cql_index_options_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(name, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    yield schema
  ensure
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

private ALL_ADAPTERS = [CQL::Adapter::SQLite, CQL::Adapter::Postgres, CQL::Adapter::CockroachDB, CQL::Adapter::MySql]

describe "index options" do
  describe "in a table block" do
    it "writes a partial index and an index on an expression" do
      [CQL::Adapter::SQLite, CQL::Adapter::Postgres, CQL::Adapter::CockroachDB].each do |adapter|
        schema = index_schema(adapter, :"index_table_#{adapter.to_s.downcase}")
        schema.ix_users.index :email, unique: true, where: "deleted_at IS NULL"
        schema.ix_users.index "lower(email)", name: "idx_ix_users_lower_email"
        schema.ix_users.index [:name, "lower(email)"], name: :idx_ix_users_mixed, where: "name <> ''"
        schema.ix_users.create_index_sqls.last(3).should eq([
          "CREATE UNIQUE INDEX IF NOT EXISTS idx_ix_users_email ON ix_users (email) WHERE deleted_at IS NULL",
          "CREATE INDEX IF NOT EXISTS idx_ix_users_lower_email ON ix_users (lower(email))",
          "CREATE INDEX IF NOT EXISTS idx_ix_users_mixed ON ix_users (name, lower(email)) WHERE name <> ''",
        ])
      end
    end

    it "puts an expression in parentheses of its own on MySQL, which has no partial index" do
      schema = index_schema(CQL::Adapter::MySql, :index_table_mysql)
      schema.ix_users.index [:name, "lower(email)"], name: :idx_ix_users_mixed
      schema.ix_users.create_index_sqls.last.should eq(
        "CREATE INDEX idx_ix_users_mixed ON ix_users (name, (lower(email)))")

      schema.ix_users.index :email, where: "deleted_at IS NULL"
      error = expect_raises(CQL::MySqlUnsupportedFeatureError, "a partial index (idx_ix_users_email WHERE deleted_at IS NULL)") do
        schema.ix_users.create_index_sqls
      end
      error.message.to_s.should contain("generated column")
    end

    it "keeps the keys, the columns and the expressions apart" do
      schema = index_schema(CQL::Adapter::Postgres, :index_keys)
      index = schema.ix_users.index [:name, "lower(email)"], name: "mixed", where: "name <> ''"
      {index.keys, index.columns, index.expressions, index.expression?, index.where}.should eq(
        {[:name, "lower(email)"], [:name], ["lower(email)"], true, "name <> ''"})
      plain = schema.ix_users.index [:name, :email]
      {plain.keys, plain.columns, plain.expression?, plain.where, plain.index_name}.should eq(
        {[:name, :email], [:name, :email], false, nil, "idx_ix_users_name_email"})
    end

    it "keeps the condition and the expressions in a copy of the declaration and through rename_index" do
      schema = index_schema(CQL::Adapter::Postgres, :index_copies)
      schema.ix_users.index :email, unique: true, where: "deleted_at IS NULL"
      schema.ix_users.index [:name, "lower(email)"], name: "idx_ix_users_mixed", where: "name <> ''"
      expected = schema.ix_users.create_index_sqls

      copy = schema.ix_users.copy_declaration(schema)
      copy.indexes.map { |index| {index.keys, index.where} }.should eq([
        {[:email] of Symbol | String, "deleted_at IS NULL"}, {[:name, "lower(email)"] of Symbol | String, "name <> ''"},
      ])
      copy.create_index_sqls.should eq(expected)

      index_alter(schema) { rename_index :idx_ix_users_mixed, :idx_ix_users_renamed }
      renamed = schema.ix_users.indexes.find!(&.index_name.==("idx_ix_users_renamed"))
      {renamed.keys, renamed.where}.should eq({[:name, "lower(email)"] of Symbol | String, "name <> ''"})
    end

    it "refuses an expression without a name, and an empty expression or condition" do
      schema = index_schema(CQL::Adapter::Postgres, :index_refusals)
      expect_raises(ArgumentError, "An index on an expression (lower(email)) needs a name: on ix_users") do
        schema.ix_users.index "lower(email)"
      end
      expect_raises(ArgumentError, "The expression of an index on ix_users is empty") do
        schema.ix_users.index " ", name: "blank"
      end
      expect_raises(ArgumentError, "where: of an index on ix_users is empty") do
        schema.ix_users.index :email, where: ""
      end
      schema.ix_users.index :name, name: "bad name; DROP"
      expect_raises(ArgumentError, "Invalid index name") { schema.ix_users.create_index_sqls }
    end
  end

  describe "in an alter block" do
    it "adds and removes them, each undoing the other" do
      schema = index_schema(CQL::Adapter::Postgres, :index_alter_pg)
      alter_table = index_alter(schema) do
        add_index :email, unique: true, where: "deleted_at IS NULL"
        add_index "lower(email)", name: :idx_lower_email
        remove_index :name, where: "name <> ''"
      end
      generator = schema.new_generator
      alter_table.statements(generator).should eq([
        "CREATE UNIQUE INDEX idx_ix_users_email ON ix_users (email) WHERE deleted_at IS NULL",
        "CREATE INDEX idx_lower_email ON ix_users (lower(email))",
        "DROP INDEX IF EXISTS idx_ix_users_name",
      ])
      alter_table.inverse_statements(generator).should eq([
        "CREATE INDEX idx_ix_users_name ON ix_users (name) WHERE name <> ''",
        "DROP INDEX IF EXISTS idx_lower_email",
        "DROP INDEX IF EXISTS idx_ix_users_email",
      ])
      alter_table.outside_transaction?(schema.dialect).should be_false
    end

    it "builds and drops concurrently on PostgreSQL, and the inverse does the same" do
      schema = index_schema(CQL::Adapter::Postgres, :index_concurrent_pg)
      alter_table = index_alter(schema) do
        add_index :email, where: "deleted_at IS NULL", concurrently: true
        remove_index :name, concurrently: true
        remove_index name: "old_idx", concurrently: true
      end
      generator = schema.new_generator
      alter_table.statements(generator).should eq([
        "CREATE INDEX CONCURRENTLY idx_ix_users_email ON ix_users (email) WHERE deleted_at IS NULL",
        "DROP INDEX CONCURRENTLY IF EXISTS idx_ix_users_name",
        "DROP INDEX CONCURRENTLY IF EXISTS old_idx",
      ])
      alter_table.outside_transaction?(schema.dialect).should be_true

      reversible = index_alter(schema) do
        add_index :email, concurrently: true
        remove_index :name, concurrently: true
      end
      reversible.inverse_statements(generator).should eq([
        "CREATE INDEX CONCURRENTLY idx_ix_users_name ON ix_users (name)",
        "DROP INDEX CONCURRENTLY IF EXISTS idx_ix_users_email",
      ])
    end

    it "leaves the word out where every build is what it is" do
      {
        CQL::Adapter::CockroachDB => ["CREATE INDEX idx_ix_users_email ON ix_users (email)", "DROP INDEX IF EXISTS idx_ix_users_name"],
        CQL::Adapter::SQLite      => ["CREATE INDEX idx_ix_users_email ON ix_users (email)", "DROP INDEX IF EXISTS idx_ix_users_name"],
        CQL::Adapter::MySql       => ["CREATE INDEX idx_ix_users_email ON ix_users (email)", "DROP INDEX idx_ix_users_name ON ix_users"],
      }.each do |adapter, statements|
        schema = index_schema(adapter, :"index_concurrent_#{adapter.to_s.downcase}")
        alter_table = index_alter(schema) do
          add_index :email, concurrently: true
          remove_index :name, concurrently: true
        end
        alter_table.statements(schema.new_generator).should eq(statements)
        alter_table.outside_transaction?(schema.dialect).should be_false
      end
    end

    it "keeps the statement of a plain index on every dialect" do
      ALL_ADAPTERS.each do |adapter|
        schema = index_schema(adapter, :"index_plain_#{adapter.to_s.downcase}")
        index_alter(schema) { add_index [:name, :email], unique: true }.statements(schema.new_generator).should eq([
          "CREATE UNIQUE INDEX idx_ix_users_name_email ON ix_users (name, email)",
        ])
      end
    end
  end

  it "does not turn outside_transaction? into a migration verb" do
    IndexSpecAfter.new(index_schema(CQL::Adapter::SQLite, :index_verbs)).responds_to?(:outside_transaction?).should be_false
  end

  describe "on a live SQLite" do
    it "creates them, reads them back and dumps them to a fixed point" do
      with_index_sqlite(:index_live_sqlite) do |schema|
        schema.table :ix_live do
          primary :id, Int64
          text :email
          text :name
          timestamp :deleted_at, null: true
          index :email, unique: true, where: "deleted_at IS NULL"
          index "lower(name)", name: "idx_ix_live_lower_name"
          index [:name, "lower(email)"], name: "idx_ix_live_mixed", where: "name <> 'a, b' AND (id > 1)"
        end
        schema.ix_live.create!
        schema.alter(:ix_live) { add_index :name, where: "deleted_at IS NOT NULL", concurrently: true }

        schema.exec("INSERT INTO ix_live (email, name, deleted_at) VALUES ('a@x', 'A', '2026-01-01')")
        schema.exec("INSERT INTO ix_live (email, name, deleted_at) VALUES ('a@x', 'A', '2026-01-02')")
        schema.exec("INSERT INTO ix_live (email, name) VALUES ('a@x', 'A')")
        schema.exec("INSERT OR IGNORE INTO ix_live (email, name) VALUES ('a@x', 'B')")
        schema.exec_query(&.query_one("SELECT COUNT(*) FROM ix_live", as: Int64)).should eq(3)

        read = schema.database.indexes(:ix_live).map { |index| {index.name, index.columns, index.unique?, index.where, index.expressions} }
        read.sort_by!(&.first).should eq([
          {"idx_ix_live_email", ["email"], true, "deleted_at IS NULL", [] of String},
          {"idx_ix_live_lower_name", ["lower(name)"], false, nil, ["lower(name)"]},
          {"idx_ix_live_mixed", ["name", "lower(email)"], false, "name <> 'a, b' AND (id > 1)", ["lower(email)"]},
          {"idx_ix_live_name", ["name"], false, "deleted_at IS NOT NULL", [] of String},
        ])
        schema.database.table(:ix_live).notes.should be_empty
        schema.database.index?(:ix_live, ["lower(name)"]).should be_true

        content = CQL::SchemaDump.new(schema).generate_schema_content(:IxLive, :ix_live)
        lines = content.lines.select(&.strip.starts_with?("index ")).map(&.strip).sort!
        lines.should eq([
          %(index ["lower(name)"], name: "idx_ix_live_lower_name"),
          %(index [:email], unique: true, where: "deleted_at IS NULL"),
          %(index [:name, "lower(email)"], name: "idx_ix_live_mixed", where: "name <> 'a, b' AND (id > 1)"),
          %(index [:name], where: "deleted_at IS NOT NULL"),
        ])

        with_index_sqlite(:index_redump_sqlite) do |copy|
          copy.table :ix_live do
            primary :id, Int64
            text :email
            text :name
            timestamp :deleted_at, null: true
            index ["lower(name)"], name: "idx_ix_live_lower_name"
            index [:email], unique: true, where: "deleted_at IS NULL"
            index [:name, "lower(email)"], name: "idx_ix_live_mixed", where: "name <> 'a, b' AND (id > 1)"
            index [:name], where: "deleted_at IS NOT NULL"
          end
          copy.ix_live.create!
          again = CQL::SchemaDump.new(copy).generate_schema_content(:IxLive, :ix_live)
          again.lines.select(&.strip.starts_with?("index ")).map(&.strip).sort!.should eq(lines)
        end

        schema.alter(:ix_live) { remove_index :email, unique: true, where: "deleted_at IS NULL" }
        schema.database.index?(:ix_live, [:email]).should be_false
      end
    end
  end

  describe "the SQLite index scanner" do
    it "cuts the keys and finds the condition in odd statements" do
      sql = <<-SQL
        CREATE UNIQUE INDEX "i x" ON "t" (a, lower(b || ', )'), "c,d" COLLATE NOCASE /* , */) -- tail
         WHERE a > 1 AND b <> ')'
        SQL
      scanned = CQL::SchemaDump::SqliteTableSql.new(sql)
      scanned.index_keys.should eq(["a", "lower(b || ', )')", %("c,d" COLLATE NOCASE)])
      scanned.index_predicate.should eq("a > 1 AND b <> ')'")
      plain = CQL::SchemaDump::SqliteTableSql.new("CREATE INDEX i ON t (a)")
      plain.index_keys.should eq(["a"])
      plain.index_predicate.should be_nil
      CQL::SchemaDump::SqliteTableSql.new("").index_keys.should be_empty
    end
  end

  describe "on a live PostgreSQL" do
    it "creates them, reads them back and dumps them to a fixed point" do
      require_postgres!
      schema = CQL::Schema.new(:index_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      copy = CQL::Schema.new(:index_live_pg_copy, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP TABLE IF EXISTS ix_live")
        schema.table :ix_live do
          primary :id, Int64
          text :email
          text :name
          timestamp :deleted_at, null: true
          index :email, unique: true, where: "deleted_at IS NULL"
          index "lower(name)", name: "idx_ix_live_lower_name"
          index [:name, "(id + 1)"], name: "idx_ix_live_mixed", where: "name <> 'a, b'"
        end
        schema.ix_live.create!
        schema.alter(:ix_live) { add_index :name, where: "deleted_at IS NOT NULL", concurrently: true }

        read = schema.database.indexes(:ix_live).map { |index| {index.name, index.columns, index.unique?, index.where, index.expressions} }
        read.sort_by!(&.first).should eq([
          {"idx_ix_live_email", ["email"], true, "(deleted_at IS NULL)", [] of String},
          {"idx_ix_live_lower_name", ["lower((name)::text)"], false, nil, ["lower((name)::text)"]},
          {"idx_ix_live_mixed", ["name", "((id + 1))"], false, "((name)::text <> 'a, b'::text)", ["((id + 1))"]},
          {"idx_ix_live_name", ["name"], false, "(deleted_at IS NOT NULL)", [] of String},
        ])
        schema.database.table(:ix_live).notes.should be_empty

        content = CQL::SchemaDump.new(schema).generate_schema_content(:IxLive, :ix_live)
        lines = content.lines.select(&.strip.starts_with?("index ")).map(&.strip).sort!
        lines.should eq([
          %(index ["lower((name)::text)"], name: "idx_ix_live_lower_name"),
          %(index [:email], unique: true, where: "(deleted_at IS NULL)"),
          %(index [:name, "((id + 1))"], name: "idx_ix_live_mixed", where: "((name)::text <> 'a, b'::text)"),
          %(index [:name], where: "(deleted_at IS NOT NULL)"),
        ])

        # What the dump wrote declares the same indexes: dumped again, the lines are the same.
        schema.exec("DROP TABLE ix_live")
        copy.table :ix_live do
          primary :id, Int64
          text :email
          text :name
          timestamp :deleted_at, null: true
          index ["lower((name)::text)"], name: "idx_ix_live_lower_name"
          index [:email], unique: true, where: "(deleted_at IS NULL)"
          index [:name, "((id + 1))"], name: "idx_ix_live_mixed", where: "((name)::text <> 'a, b'::text)"
          index [:name], where: "(deleted_at IS NOT NULL)"
        end
        copy.ix_live.create!
        again = CQL::SchemaDump.new(copy).generate_schema_content(:IxLive, :ix_live)
        again.lines.select(&.strip.starts_with?("index ")).map(&.strip).sort!.should eq(lines)

        copy.alter(:ix_live) { remove_index :name, where: "(deleted_at IS NOT NULL)", concurrently: true }
        copy.database.index?(:ix_live, name: "idx_ix_live_name").should be_false
      ensure
        schema.exec("DROP TABLE IF EXISTS ix_live")
        schema.close
        copy.close
      end
    end

    it "refuses a concurrent index inside a transaction, and runs it in a migration without one" do
      require_postgres!
      schema = CQL::Schema.new(:index_migration_pg, postgres_database_url, CQL::Adapter::Postgres)
      registered = CQL::Migrator.migrations.dup
      begin
        schema.exec("DROP TABLE IF EXISTS ix_live")
        schema.exec("DROP TABLE IF EXISTS index_spec_ledger")
        schema.table :ix_live do
          primary :id, Int64
          text :email
          text :name
          timestamp :deleted_at, null: true
        end
        schema.ix_live.create!

        error = expect_raises(CQL::DialectError, "a concurrent index change inside a transaction") do
          schema.transaction { schema.alter(:ix_live) { add_index :name, concurrently: true } }
        end
        error.message.to_s.should contain("disable_ddl_transaction!")
        schema.database.index?(:ix_live, [:name]).should be_false

        # Refused before anything ran: what the block declared is taken back.
        expect_raises(CQL::DialectError) do
          schema.transaction do
            schema.alter(:ix_live) { add_column :refused, Int32, null: true; add_index :name, concurrently: true }
          end
        end
        schema.ix_live.columns.has_key?(:refused).should be_false
        # Outside a transaction the first statement fails (no such column): nothing ran, so the same holds.
        expect_raises(Exception) do
          schema.alter(:ix_live) { add_index "no_such_column + 1", name: "ix_bad", concurrently: true; add_column :later, Int32, null: true }
        end
        schema.ix_live.columns.has_key?(:later).should be_false
        schema.database.column?(:ix_live, :later).should be_false

        CQL::Migrator.migrations = [IndexSpecConcurrent.as(CQL::BaseMigration.class)]
        migrator = CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :index_spec_ledger, auto_sync: false))
        migrator.up
        index = schema.database.indexes(:ix_live).find!(&.name.==("idx_ix_live_email"))
        {index.unique?, index.where}.should eq({true, "(deleted_at IS NULL)"})
        migrator.rollback
        schema.database.index?(:ix_live, [:email]).should be_false

        # Rolled back together with a migration that has a DDL transaction: each in its own way, newest first.
        CQL::Migrator.migrations = [IndexSpecConcurrent.as(CQL::BaseMigration.class), IndexSpecAfter.as(CQL::BaseMigration.class)]
        mixed = CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :index_spec_ledger, auto_sync: false))
        mixed.up
        {schema.database.index?(:ix_live, [:email]), schema.database.column?(:ix_live, :note)}.should eq({true, true})
        mixed.rollback(2)
        {schema.database.index?(:ix_live, [:email]), schema.database.column?(:ix_live, :note)}.should eq({false, false})
        mixed.applied_migrations.should be_empty

        CQL::Migrator.migrations = [IndexSpecInTransaction.as(CQL::BaseMigration.class)]
        blocked = CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :index_spec_ledger, auto_sync: false))
        expect_raises(Exception, "disable_ddl_transaction!") { blocked.up }
        schema.database.index?(:ix_live, [:name]).should be_false
      ensure
        CQL::Migrator.migrations = registered
        schema.exec("DROP TABLE IF EXISTS ix_live")
        schema.exec("DROP TABLE IF EXISTS index_spec_ledger")
        schema.close
      end
    end
  end
end
