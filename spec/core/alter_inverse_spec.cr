require "../spec_helper"

private def inverse_tables(schema : CQL::Schema) : CQL::Table
  schema.table :inverse_owners do
    primary :id, Int64
  end
  schema.table :inverse_items do
    primary :id, Int64
    column :name, String
    column :price, Int32, default: 1
    column :owner_id, Int64, null: true
    column :legacy, Int32, null: true
  end
end

# Never connect: nothing is executed.
private def pg_inverse : CQL::Table
  inverse_tables CQL::Schema.new(:alter_inverse_pg, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
end

private def mysql_inverse : CQL::Table
  inverse_tables CQL::Schema.new(:alter_inverse_mysql, "mysql://localhost/cql_spec", CQL::Adapter::MySql,
    source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
end

private def sqlite_inverse : CQL::Table
  inverse_tables CQL::Schema.new(:alter_inverse_sqlite, "sqlite3://%3Amemory%3A?initial_pool_size=0", CQL::Adapter::SQLite)
end

# The SQL of a block, and the SQL that undoes it.
private def both_ways(table : CQL::Table, adapter : CQL::Adapter, &) : {Array(String), Array(String)}
  alter = CQL::AlterTable.new(table, table.schema)
  with alter yield
  generator = Expression::Generator.new(adapter)
  {alter.statements(generator), alter.inverse_statements(generator)}
end

private def inverse_of(table : CQL::Table, adapter : CQL::Adapter = CQL::Adapter::Postgres, &) : Array(String)
  alter = CQL::AlterTable.new(table, table.schema)
  with alter yield
  alter.inverse_statements(Expression::Generator.new(adapter))
end

private def statements_of(table : CQL::Table, adapter : CQL::Adapter = CQL::Adapter::Postgres, &) : Array(String)
  alter = CQL::AlterTable.new(table, table.schema)
  with alter yield
  alter.statements(Expression::Generator.new(adapter))
end

private def irreversible(needs : String, &) : Nil
  error = expect_raises(CQL::IrreversibleMigration) do
    table = pg_inverse
    alter = CQL::AlterTable.new(table, table.schema)
    with alter yield
    alter.inverse_statements(Expression::Generator.new(CQL::Adapter::Postgres))
  end
  error.message.to_s.should contain(needs)
end

# What the database holds for a table, in an order that does not depend on when a column was added.
private def live_shape(db : CQL::Database, table : Symbol)
  {
    db.columns(table).map(&.inspect).sort!,
    db.indexes(table).map(&.inspect).sort!,
    db.foreign_keys(table).map(&.inspect).sort!,
    db.unique_constraints(table).map(&.inspect).sort!,
    db.checks(table).map(&.inspect).sort!,
  }
end

# What a table declares, as plain values.
private def declared_shape(table : CQL::Table)
  {
    table.table_name,
    table.columns.map { |name, column| {name.to_s, column.type.to_s, column.null?.to_s, column.default.to_s, column.table.try(&.table_name).to_s} }.sort!,
    table.indexes.map(&.index_name),
    table.check_constraints.map { |check| {check.name, check.condition} },
    table.unique_constraints.map { |unique| {unique.name, unique.columns} },
  }
end

describe "CQL::AlterTable#inverse_statements" do
  describe "each change renders the SQL of its opposite" do
    it "add_column and remove_column with a type" do
      inverse_of(pg_inverse) { add_column :slug, String, null: true }
        .should eq(statements_of(pg_inverse) { remove_column :slug })
      inverse_of(pg_inverse) { remove_column :legacy, Int32, null: true }
        .should eq(statements_of(pg_inverse) { add_column :legacy, Int32, null: true })
      inverse_of(pg_inverse) { remove_column :code, String, null: false, default: "x", size: 8 }
        .should eq(["ALTER TABLE inverse_items ADD COLUMN code VARCHAR(8) DEFAULT 'x' NOT NULL"])
      inverse_of(sqlite_inverse, CQL::Adapter::SQLite) { add_column :slug, String }
        .should eq(statements_of(sqlite_inverse, CQL::Adapter::SQLite) { remove_column :slug })
    end

    it "an indexed column takes its index with it, both ways" do
      forward, back = both_ways(pg_inverse, CQL::Adapter::Postgres) { add_column :slug, String, index: true }
      back.should eq(["DROP INDEX IF EXISTS idx_inverse_items_slug", "ALTER TABLE inverse_items DROP COLUMN slug"])
      removed, restored = both_ways(pg_inverse, CQL::Adapter::Postgres) { remove_column :slug, String, null: true, index: true }
      removed.should eq(back)
      restored.should eq(forward)
    end

    it "rename_column, rename_table and rename_index swap their names" do
      inverse_of(pg_inverse) { rename_column :name, :title }
        .should eq(["ALTER TABLE inverse_items RENAME COLUMN title TO name"])
      inverse_of(mysql_inverse, CQL::Adapter::MySql) { rename_column :name, :title }
        .should eq(["ALTER TABLE inverse_items CHANGE title name VARCHAR(255) NOT NULL"])
      inverse_of(pg_inverse) { rename_table :inverse_things }
        .should eq(["ALTER TABLE inverse_things RENAME TO inverse_items"])
      inverse_of(pg_inverse) { rename_index :ix_a, :ix_b }.should eq(["ALTER INDEX ix_b RENAME TO ix_a"])
      inverse_of(pg_inverse) { rename_index "audit.ix_a", :ix_b }.should eq(["ALTER INDEX audit.ix_b RENAME TO ix_a"])
      inverse_of(mysql_inverse, CQL::Adapter::MySql) { rename_index :ix_a, :ix_b }
        .should eq(["ALTER TABLE inverse_items RENAME INDEX ix_b TO ix_a"])
    end

    it "change_column goes back to the type given with from:" do
      forward, back = both_ways(pg_inverse, CQL::Adapter::Postgres) { change_column :price, Int64, from: Int32 }
      forward.should eq(["ALTER TABLE inverse_items ALTER COLUMN price TYPE BIGINT"])
      back.should eq(["ALTER TABLE inverse_items ALTER COLUMN price TYPE INTEGER"])
      inverse_of(pg_inverse) { change_column :name, Int32, from: String, from_size: 8 }
        .should eq(["ALTER TABLE inverse_items ALTER COLUMN name TYPE VARCHAR(8)"])
      inverse_of(pg_inverse) { change_column :name, Int32, from: String, from_sql_type: :text }
        .should eq(["ALTER TABLE inverse_items ALTER COLUMN name TYPE TEXT"])
      inverse_of(mysql_inverse, CQL::Adapter::MySql) { change_column :price, Int64, from: Int32 }
        .should eq(["ALTER TABLE inverse_items MODIFY COLUMN price INT DEFAULT 1 NOT NULL"])
    end

    it "add_index and remove_index by columns" do
      inverse_of(pg_inverse) { add_index [:name, :price], unique: true }
        .should eq(statements_of(pg_inverse) { remove_index [:name, :price] })
      inverse_of(pg_inverse) { remove_index [:name, :price], unique: true }
        .should eq(statements_of(pg_inverse) { add_index [:name, :price], unique: true })
      inverse_of(pg_inverse) { add_index [:name, :price], unique: true }
        .should eq(["DROP INDEX IF EXISTS idx_inverse_items_name_price"])
      inverse_of(pg_inverse) { remove_index [:name, :price], unique: true }
        .should eq(["CREATE UNIQUE INDEX idx_inverse_items_name_price ON inverse_items (name, price)"])
      inverse_of(pg_inverse) { remove_index :name, name: :items_by_name }
        .should eq(["CREATE INDEX items_by_name ON inverse_items (name)"])
      inverse_of(mysql_inverse, CQL::Adapter::MySql) { add_index :name }
        .should eq(["DROP INDEX idx_inverse_items_name ON inverse_items"])
    end

    it "add_foreign_key and remove_foreign_key with its definition" do
      forward, back = both_ways(pg_inverse, CQL::Adapter::Postgres) { add_foreign_key :owner_id, references: :inverse_owners, on_delete: :cascade }
      back.should eq(["ALTER TABLE inverse_items DROP CONSTRAINT fk_inverse_items_owner_id"])
      removed, restored = both_ways(pg_inverse, CQL::Adapter::Postgres) do
        remove_foreign_key columns: :owner_id, references: :inverse_owners, on_delete: :cascade
      end
      removed.should eq(back)
      restored.should eq(forward)
      inverse_of(pg_inverse) { remove_foreign_key :fk_owner, columns: :owner_id, references: :inverse_owners }.first
        .should start_with("ALTER TABLE inverse_items ADD CONSTRAINT fk_owner FOREIGN KEY (owner_id) REFERENCES inverse_owners (id)")
      inverse_of(mysql_inverse, CQL::Adapter::MySql) { add_foreign_key :owner_id, references: :inverse_owners, name: :fk_owner }
        .should eq(["ALTER TABLE inverse_items DROP FOREIGN KEY fk_owner"])
    end

    it "add_check and remove_check with its condition" do
      inverse_of(pg_inverse) { add_check "price > 0" }.should eq(statements_of(pg_inverse) { remove_check "price > 0" })
      inverse_of(pg_inverse) { remove_check "price > 0" }.should eq(statements_of(pg_inverse) { add_check "price > 0" })
      inverse_of(pg_inverse) { remove_check "price > 0", name: :price_positive }
        .should eq(["ALTER TABLE inverse_items ADD CONSTRAINT price_positive CHECK (price > 0)"])
    end

    it "add_unique and remove_unique with its columns" do
      inverse_of(pg_inverse) { add_unique [:name, :price] }.should eq(statements_of(pg_inverse) { remove_unique [:name, :price] })
      inverse_of(pg_inverse) { remove_unique [:name, :price] }.should eq(statements_of(pg_inverse) { add_unique [:name, :price] })
      inverse_of(pg_inverse) { remove_unique :name, name: :one_name }
        .should eq(["ALTER TABLE inverse_items ADD CONSTRAINT one_name UNIQUE (name)"])
      inverse_of(mysql_inverse, CQL::Adapter::MySql) { add_unique :name }
        .should eq(["ALTER TABLE inverse_items DROP INDEX uq_inverse_items_name"])
    end

    it "change_default goes back to the default given with from:" do
      inverse_of(pg_inverse) { change_default :price, from: 1, to: 5 }
        .should eq(["ALTER TABLE inverse_items ALTER COLUMN price SET DEFAULT 1"])
      inverse_of(pg_inverse) { change_default :price, from: nil, to: 5 }
        .should eq(["ALTER TABLE inverse_items ALTER COLUMN price DROP DEFAULT"])
      inverse_of(pg_inverse) { change_default :price, from: 1, to: nil }
        .should eq(["ALTER TABLE inverse_items ALTER COLUMN price SET DEFAULT 1"])
    end

    it "change_null flips, and leaves filled rows as they are" do
      inverse_of(pg_inverse) { change_null :name, true }.should eq(["ALTER TABLE inverse_items ALTER COLUMN name SET NOT NULL"])
      forward, back = both_ways(pg_inverse, CQL::Adapter::Postgres) { change_null :owner_id, false, default: 0_i64 }
      forward.size.should eq(2)
      back.should eq(["ALTER TABLE inverse_items ALTER COLUMN owner_id DROP NOT NULL"])
      inverse_of(mysql_inverse, CQL::Adapter::MySql) { change_null :name, true }
        .should eq(["ALTER TABLE inverse_items MODIFY COLUMN name VARCHAR(255) NOT NULL"])
    end
  end

  it "undoes a block last change first, naming the table as it was at each step" do
    back = inverse_of(pg_inverse) do
      add_column :slug, String, null: true
      rename_column :name, :title
      rename_table :inverse_things
      add_index :slug
    end
    back.should eq([
      "DROP INDEX IF EXISTS idx_inverse_things_slug",
      "ALTER TABLE inverse_things RENAME TO inverse_items",
      "ALTER TABLE inverse_items RENAME COLUMN title TO name",
      "ALTER TABLE inverse_items DROP COLUMN slug",
    ])
  end

  it "the inverse of an inverse is the change" do
    action = Expression::RenameIndex.new(pg_inverse, "audit.ix_a", "ix_b")
    again = action.inverse.not_nil!.inverse.not_nil!.as(Expression::RenameIndex)
    {again.old_name, again.new_name}.should eq({"audit.ix_a", "ix_b"})

    table = pg_inverse
    generator = Expression::Generator.new(CQL::Adapter::Postgres)
    alter = CQL::AlterTable.new(table, table.schema)
    alter.add_column :slug, String, null: true, index: true
    alter.remove_column :legacy, Int32, null: true
    alter.change_column :price, Int64, from: Int32
    alter.change_default :price, from: 1, to: 5
    alter.change_null :owner_id, false
    alter.add_check "price > 0"
    alter.remove_unique [:name, :price]
    alter.add_foreign_key :owner_id, references: :inverse_owners
    alter.remove_index :name, unique: true
    alter.rename_column :name, :title
    alter.rename_table :inverse_things
    forward = alter.statements(generator)
    twice = alter.@statements.compact_map(&.inverse).compact_map(&.inverse).map(&.accept(generator))
    twice.should eq(forward)
  end

  it "does not touch the table's declaration" do
    table = pg_inverse
    alter = CQL::AlterTable.new(table, table.schema)
    alter.rename_column :name, :title
    alter.inverse_statements(Expression::Generator.new(CQL::Adapter::Postgres))
    table.columns.has_key?(:title).should be_true
    table.columns.has_key?(:name).should be_false
  end

  describe "#undo_declaration" do
    it "puts the declaration back to what it was before the block, for every change" do
      table = pg_inverse
      table.index :price, name: "by_price"
      table.check "price < 1000", name: "cheap"
      before = declared_shape(table)

      alter = CQL::AlterTable.new(table, table.schema)
      alter.add_column :slug, String, null: true, index: true
      alter.remove_column :legacy, Int32, null: true
      alter.change_column :price, Int64, from: Int32
      alter.change_default :price, from: 1, to: 5
      alter.change_null :owner_id, false, default: 0_i64
      alter.add_check "price > 0"
      alter.remove_check "price < 1000", name: :cheap
      alter.add_unique [:name, :price]
      alter.rename_index :by_price, :price_lookup
      alter.rename_column :name, :title
      alter.rename_table :inverse_things
      declared_shape(table).should_not eq(before)
      table.schema.tables.has_key?(:inverse_items).should be_false

      alter.undo_declaration
      declared_shape(table).should eq(before)
      table.schema.tables[:inverse_items].should be(table)
      table.schema.tables.has_key?(:inverse_things).should be_false
    end

    it "follows an index renamed under its schema-qualified name, there and back" do
      table = pg_inverse
      table.index :price, name: "by_price"
      alter = CQL::AlterTable.new(table, table.schema)
      alter.rename_index "audit.by_price", :price_lookup
      table.indexes.map(&.index_name).should eq(["price_lookup"])
      alter.undo_declaration
      table.indexes.map(&.index_name).should eq(["by_price"])
    end

    it "raises for a block with an irreversible change" do
      table = pg_inverse
      alter = CQL::AlterTable.new(table, table.schema)
      alter.remove_column :legacy
      expect_raises(CQL::IrreversibleMigration) { alter.undo_declaration }
    end
  end

  describe "a change that was not told what it undoes" do
    it "raises CQL::IrreversibleMigration, a MigrationError, naming the missing argument" do
      irreversible("remove_column :legacy cannot be reversed: give the column's type and options") { remove_column :legacy }
      irreversible("change_column :price cannot be reversed: give the type it had, as in change_column :price, Int64, from:") { change_column :price, Int64 }
      irreversible(%(remove_index name: "items_by_name" cannot be reversed: give its columns)) { remove_index name: :items_by_name }
      irreversible("remove_foreign_key :fk_owner cannot be reversed: give its columns and the table it references") { remove_foreign_key :fk_owner }
      irreversible("remove_check name: :price_positive cannot be reversed: give its condition") { remove_check name: :price_positive }
      irreversible("remove_unique name: :one_name cannot be reversed: give its columns") { remove_unique name: :one_name }
      irreversible("change_default :price cannot be reversed: give the default it had, as in change_default :price, from: nil, to: 5") { change_default :price, to: 5 }
      CQL::IrreversibleMigration.new("x", "y").should be_a(CQL::MigrationError)
    end

    it "refuses the whole block when one change in it has no inverse" do
      irreversible("remove_column :legacy") do
        add_column :slug, String
        remove_column :legacy
      end
    end
  end

  describe "on a live SQLite" do
    it "returns the table to what it was" do
      db_file = File.join(Dir.tempdir, "cql_alter_inverse_#{Process.pid}_#{Random::Secure.hex(4)}.db")
      schema = CQL::Schema.new(:alter_inverse_sqlite_live, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
      table = inverse_tables(schema)
      schema.inverse_owners.create!
      table.create!
      db = schema.database
      before = live_shape(db, :inverse_items)

      alter = CQL::AlterTable.new(table, schema)
      alter.add_column :slug, String, null: true, index: true
      alter.remove_column :legacy, Int32, null: true
      alter.rename_column :name, :title
      alter.add_index [:title, :price], unique: true
      alter.rename_table :inverse_things
      generator = Expression::Generator.new(CQL::Adapter::SQLite)
      alter.statements(generator).each { |sql| schema.exec(sql) }
      db.table?(:inverse_items).should be_false
      live_shape(db, :inverse_things).should_not eq(before)

      alter.inverse_statements(generator).each { |sql| schema.exec(sql) }
      live_shape(db, :inverse_items).should eq(before)
    ensure
      schema.try(&.close)
      File.delete(db_file) if db_file && File.exists?(db_file)
    end
  end

  describe "on a live PostgreSQL" do
    it "returns the table to what it was" do
      require_postgres!
      schema = CQL::Schema.new(:alter_inverse_live, postgres_database_url, CQL::Adapter::Postgres)
      begin
        %w[inverse_things inverse_items inverse_owners].each { |name| schema.exec("DROP TABLE IF EXISTS #{name}") }
        table = inverse_tables(schema)
        schema.inverse_owners.create!
        table.create!
        schema.exec("CREATE INDEX inverse_by_price ON inverse_items (price)")
        schema.exec("ALTER TABLE inverse_items ADD CONSTRAINT inverse_cheap CHECK (price < 1000)")
        db = schema.database
        before = live_shape(db, :inverse_items)

        alter = CQL::AlterTable.new(table, schema)
        alter.add_column :slug, String, null: true, index: true
        alter.remove_column :legacy, Int32, null: true
        alter.change_column :price, Int64, from: Int32
        alter.change_default :price, from: 1, to: 5
        alter.change_null :owner_id, false, default: 0_i64
        alter.add_foreign_key :owner_id, references: :inverse_owners, on_delete: :cascade
        alter.add_check "price > 0"
        alter.remove_check "price < 1000", name: :inverse_cheap
        alter.add_unique [:name, :price]
        alter.rename_index :inverse_by_price, :inverse_price
        alter.remove_index :price, name: :inverse_price
        alter.rename_column :name, :title
        alter.rename_table :inverse_things
        generator = Expression::Generator.new(CQL::Adapter::Postgres)
        alter.statements(generator).each { |sql| schema.exec(sql) }
        db.table?(:inverse_items).should be_false
        live_shape(db, :inverse_things).should_not eq(before)

        alter.inverse_statements(generator).each { |sql| schema.exec(sql) }
        live_shape(db, :inverse_items).should eq(before)
      ensure
        %w[inverse_things inverse_items inverse_owners].each { |name| schema.exec("DROP TABLE IF EXISTS #{name}") }
        schema.close
      end
    end
  end
end
