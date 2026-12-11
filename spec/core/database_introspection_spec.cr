require "../spec_helper"

private def with_sqlite_database(*ddl : String, &)
  db_file = File.join(Dir.tempdir, "cql_introspection_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:introspection, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    ddl.each { |sql| schema.exec(sql) }
    yield schema.database, schema
  ensure
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

private SHOP_DDL = {
  "CREATE TABLE owners (id INTEGER PRIMARY KEY, email TEXT NOT NULL UNIQUE)",
  "CREATE TABLE items (id INTEGER PRIMARY KEY, owner_id BIGINT NOT NULL REFERENCES owners (id) ON DELETE CASCADE, " \
  "slug TEXT NOT NULL, note TEXT DEFAULT 'none', price INTEGER NOT NULL CHECK (price > 0), a INTEGER NOT NULL, " \
  "CONSTRAINT uk_items UNIQUE (a, slug))",
  "CREATE UNIQUE INDEX items_slug ON items (slug)",
  "CREATE INDEX items_a_price ON items (a, price)",
  "CREATE INDEX items_part ON items (a) WHERE a > 1",
  "CREATE INDEX items_down ON items (price DESC)",
  "CREATE TABLE pairs (x INTEGER NOT NULL, y INTEGER NOT NULL, PRIMARY KEY (y, x))",
}

describe CQL::Database do
  it "lists the tables of the live database, sorted, and says whether one is there" do
    with_sqlite_database(*SHOP_DDL) do |db|
      db.tables.should eq(["items", "owners", "pairs"])
      db.table?(:items).should be_true
      db.table?("owners").should be_true
      db.table?(:nope).should be_false
    end
  end

  it "reads a table's columns with their type, nullability, default and keys" do
    with_sqlite_database(*SHOP_DDL) do |db|
      columns = db.columns(:items)

      columns.map(&.name).should eq(["id", "owner_id", "slug", "note", "price", "a"])
      columns.map(&.type).should eq(["Int32", "Int64", "String", "String", "Int32", "Int32"])
      columns.select(&.null?).map(&.name).should eq(["note"])
      columns.select(&.primary?).map(&.name).should eq(["id"])
      db.table(:items).column(:note).try(&.default).should eq("'none'")
      db.table(:owners).column("email").try(&.unique?).should be_true
      db.column?(:items, :slug).should be_true
      db.column?(:items, :nope).should be_false
      db.column?(:nope, :slug).should be_false
    end
  end

  it "reads the primary key in key order" do
    with_sqlite_database(*SHOP_DDL) do |db|
      db.primary_key(:items).should eq(["id"])
      db.primary_key(:pairs).should eq(["y", "x"])
    end
  end

  it "reads indexes, and finds one by its columns or its name" do
    with_sqlite_database(*SHOP_DDL) do |db|
      db.indexes(:items).map { |index| {index.name, index.columns, index.unique?} }.sort_by!(&.first)
        .should eq([{"items_a_price", ["a", "price"], false}, {"items_part", ["a"], false}, {"items_slug", ["slug"], true}])
      db.indexes(:items).find!(&.name.==("items_part")).where.should eq("a > 1")
      db.index?(:items, [:slug]).should be_true
      db.index?(:items, [:slug], unique: false).should be_false
      db.index?(:items, ["a", "price"]).should be_true
      db.index?(:items, [:price, :a]).should be_false
      db.index?(:items, name: :items_slug, unique: true).should be_true
      db.index?(:items, name: "items_part").should be_true
      db.index?(:nope, [:slug]).should be_false
    end
  end

  it "reads foreign keys, unique constraints and checks" do
    with_sqlite_database(*SHOP_DDL) do |db|
      db.foreign_keys(:items).map { |key| {key.columns, key.references_table, key.references_columns, key.on_delete, key.on_update} }
        .should eq([{["owner_id"], "owners", ["id"], "cascade", "no_action"}])
      db.unique_constraints(:items).map { |unique| {unique.columns, unique.name} }.should eq([{["a", "slug"], "uk_items"}])
      db.checks(:items).map(&.condition).should eq(["price > 0"])
    end
  end

  it "says in the table's notes what CQL cannot express" do
    with_sqlite_database(*SHOP_DDL) do |db|
      db.table(:items).notes.should eq([%(index "items_down" is not dumped: it has a descending column)])
    end
  end

  it "raises TableNotFound, naming the table and the ones there are, for a table the database lacks" do
    with_sqlite_database(*SHOP_DDL) do |db|
      error = expect_raises(CQL::Database::TableNotFound, %(The database has no table "nope"; it has items, owners, pairs)) do
        db.columns(:nope)
      end
      error.table.should eq("nope")
      expect_raises(CQL::Database::TableNotFound) { db.indexes("items; DROP TABLE items") }
      db.table?(:items).should be_true
    end
  end

  it "raises TableNotFound from every reader of one table, and matches names exactly" do
    with_sqlite_database(*SHOP_DDL) do |db|
      expect_raises(CQL::Database::TableNotFound) { db.table(:nope) }
      expect_raises(CQL::Database::TableNotFound) { db.primary_key(:nope) }
      expect_raises(CQL::Database::TableNotFound) { db.foreign_keys(:nope) }
      expect_raises(CQL::Database::TableNotFound) { db.unique_constraints(:nope) }
      expect_raises(CQL::Database::TableNotFound) { db.checks(:nope) }
      db.table?("ITEMS").should be_false
      db.index?(:items, ["a", :price], unique: true).should be_false
      db.index?(:items, ["a", :price]).should be_true
    end
  end

  it "reports only SQLite's rowid key as not null: any other primary key takes NULL unless it says NOT NULL" do
    with_sqlite_database(
      "CREATE TABLE k_rowid (id INTEGER PRIMARY KEY)",
      "CREATE TABLE k_int (id INT PRIMARY KEY)",
      "CREATE TABLE k_sized (id INTEGER(11) PRIMARY KEY)",
      "CREATE TABLE k_big (id BIGINT PRIMARY KEY)",
      "CREATE TABLE k_pair (a INTEGER, b INTEGER, PRIMARY KEY (a, b))") do |db|
      %w[k_rowid k_int k_sized k_big].map { |table| db.columns(table).first.null? }.should eq([false, true, true, true])
      db.columns(:k_pair).map(&.null?).should eq([true, true])
    end
  end

  it "reads the catalog on every call, and inside a transaction sees its DDL" do
    with_sqlite_database(*SHOP_DDL) do |db, schema|
      schema.exec("CREATE TABLE later (id INTEGER PRIMARY KEY)")
      db.table?(:later).should be_true

      schema.transaction do |tx|
        schema.exec("ALTER TABLE later ADD COLUMN extra TEXT")
        db.column?(:later, :extra).should be_true
        tx.rollback
      end
      db.column?(:later, :extra).should be_false
    end
  end

  it "reads one table whatever another holds: a foreign key the dump refuses is a note, not an error" do
    with_sqlite_database(
      "CREATE TABLE keyless (a INTEGER)",
      "CREATE TABLE odd (id INTEGER PRIMARY KEY, k INTEGER REFERENCES keyless)",
      "CREATE TABLE fine (id INTEGER PRIMARY KEY)") do |db, schema|
      db.columns(:fine).map(&.name).should eq(["id"])
      db.foreign_keys(:odd).should be_empty
      db.table(:odd).notes.size.should eq(1)
      db.table(:odd).notes.first.should contain("keyless has no primary key")
      expect_raises(CQL::SchemaDump::Error) { CQL::SchemaDump.open(schema, &.generate_schema_content(:OddDB, :odd_db)) }
    end
  end

  it "reads a PostgreSQL database: the current schema's tables, columns, keys, indexes and constraints" do
    require_postgres!
    schema = CQL::Schema.new(:introspection_pg, postgres_database_url, CQL::Adapter::Postgres)
    begin
      schema.exec("DROP TABLE IF EXISTS intro_items, intro_owners")
      schema.exec("DROP SCHEMA IF EXISTS intro_other CASCADE")
      schema.exec("CREATE TABLE intro_owners (id SERIAL PRIMARY KEY, email TEXT NOT NULL UNIQUE)")
      schema.exec("CREATE TABLE intro_items (tenant INTEGER NOT NULL, id INTEGER NOT NULL, owner_id INTEGER NOT NULL " \
                  "REFERENCES intro_owners (id) ON DELETE CASCADE, slug TEXT, price INTEGER NOT NULL DEFAULT 1, " \
                  "PRIMARY KEY (tenant, id), CONSTRAINT intro_price CHECK (price > 0), CONSTRAINT intro_uk UNIQUE (tenant, slug))")
      schema.exec("CREATE INDEX intro_items_slug ON intro_items (slug)")
      schema.exec("CREATE SCHEMA intro_other")
      schema.exec("CREATE TABLE intro_other.intro_elsewhere (id INTEGER)")
      db = schema.database

      db.tables.should contain("intro_items")
      db.table?(:intro_elsewhere).should be_false
      db.columns(:intro_items).map { |column| {column.name, column.type, column.null?} }
        .should eq([{"tenant", "Int32", false}, {"id", "Int32", false}, {"owner_id", "Int32", false},
                    {"slug", "String", true}, {"price", "Int32", false}])
      db.table(:intro_items).column(:price).try(&.default).should eq("1")
      db.primary_key(:intro_items).should eq(["tenant", "id"])
      db.index?(:intro_items, [:slug]).should be_true
      db.index?(:intro_items, name: "intro_items_slug", unique: true).should be_false
      db.foreign_keys(:intro_items).map { |key| {key.columns, key.references_table, key.on_delete} }
        .should eq([{["owner_id"], "intro_owners", "cascade"}])
      db.unique_constraints(:intro_items).map { |unique| {unique.columns, unique.name} }.should eq([{["tenant", "slug"], "intro_uk"}])
      db.checks(:intro_items).map { |check| {check.condition, check.name} }.should eq([{"(price > 0)", "intro_price"}])
      expect_raises(CQL::Database::TableNotFound) { db.columns(:intro_elsewhere) }
    ensure
      schema.exec("DROP TABLE IF EXISTS intro_items, intro_owners")
      schema.exec("DROP SCHEMA IF EXISTS intro_other CASCADE")
      schema.close
    end
  end
end
