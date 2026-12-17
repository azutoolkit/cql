require "../spec_helper"

private def alter_items_table(schema : CQL::Schema) : CQL::Table
  schema.table :alter_items do
    primary :id, Int32
    column :name, String
    column :price, Int32, default: 1
    timestamp :seen_at, null: true
    index :name
  end
end

# Never connect: nothing is executed.
private def pg_items : CQL::Table
  alter_items_table CQL::Schema.new(:alter_constraints_pg, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
end

private def cockroach_items : CQL::Table
  alter_items_table CQL::Schema.new(:alter_constraints_crdb, "cockroachdb://localhost:1/none?initial_pool_size=0", CQL::Adapter::CockroachDB)
end

private def mysql_items : CQL::Table
  alter_items_table CQL::Schema.new(:alter_constraints_mysql, "mysql://localhost/cql_spec", CQL::Adapter::MySql,
    source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
end

private def sqlite_items : CQL::Table
  alter_items_table CQL::Schema.new(:alter_constraints_sqlite, "sqlite3://%3Amemory%3A?initial_pool_size=0", CQL::Adapter::SQLite)
end

private def alter_statements(table : CQL::Table, adapter : CQL::Adapter, &) : Array(String)
  alter = CQL::AlterTable.new(table, table.schema)
  with alter yield
  alter.statements(Expression::Generator.new(adapter))
end

describe "CQL::AlterTable constraints, defaults and nullability" do
  describe "#add_check and #remove_check" do
    it "names the constraint after its condition, and drops that name" do
      {pg_items => CQL::Adapter::Postgres, cockroach_items => CQL::Adapter::CockroachDB}.each do |table, adapter|
        added = alter_statements(table, adapter) { add_check "price > 0" }
        added.size.should eq(1)
        name = added[0].match!(/\AALTER TABLE alter_items ADD CONSTRAINT (chk_alter_items_[0-9a-f]{8}) CHECK \(price > 0\)\z/)[1]
        alter_statements(table, adapter) { remove_check "price > 0" }.should eq(["ALTER TABLE alter_items DROP CONSTRAINT #{name}"])
        alter_statements(table, adapter) { remove_check "price > 1" }.should_not eq(["ALTER TABLE alter_items DROP CONSTRAINT #{name}"])
      end
    end

    it "takes and drops a given name" do
      alter_statements(pg_items, CQL::Adapter::Postgres) do
        add_check "price > 0", name: :price_positive
        remove_check name: "price_positive"
      end.should eq(["ALTER TABLE alter_items ADD CONSTRAINT price_positive CHECK (price > 0)",
                     "ALTER TABLE alter_items DROP CONSTRAINT price_positive"])
    end

    it "follows the change in the table's declaration" do
      table = pg_items
      alter_statements(table, CQL::Adapter::Postgres) { add_check "price > 0", name: :price_positive }
      table.check_constraints.map(&.name).should eq(["price_positive"])
      alter_statements(table, CQL::Adapter::Postgres) { remove_check name: :price_positive }
      table.check_constraints.should be_empty
    end

    it "is refused on MySQL and SQLite" do
      expect_raises(CQL::MySqlUnsupportedFeatureError) { alter_statements(mysql_items, CQL::Adapter::MySql) { add_check "price > 0" } }
      expect_raises(CQL::MySqlUnsupportedFeatureError) { alter_statements(mysql_items, CQL::Adapter::MySql) { remove_check "price > 0" } }
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /adding a constraint/) { alter_statements(sqlite_items, CQL::Adapter::SQLite) { add_check "price > 0" } }
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /dropping a constraint/) { alter_statements(sqlite_items, CQL::Adapter::SQLite) { remove_check "price > 0" } }
    end

    it "refuses a name that is not an identifier or is longer than 63 characters" do
      expect_raises(Exception, /constraint name/) do
        alter_statements(pg_items, CQL::Adapter::Postgres) { add_check "price > 0", name: "x; DROP TABLE alter_items" }
      end
      expect_raises(ArgumentError, /longer than 63 characters/) do
        alter_statements(pg_items, CQL::Adapter::Postgres) { remove_check name: "c" * 64 }
      end
    end
  end

  describe "#add_unique and #remove_unique" do
    it "names the constraint uq_<table>_<columns> and drops it the dialect's way" do
      alter_statements(pg_items, CQL::Adapter::Postgres) do
        add_unique [:name, :price]
        add_unique :name, name: :one_name
        remove_unique [:name, :price]
        remove_unique name: :one_name
      end.should eq(["ALTER TABLE alter_items ADD CONSTRAINT uq_alter_items_name_price UNIQUE (name, price)",
                     "ALTER TABLE alter_items ADD CONSTRAINT one_name UNIQUE (name)",
                     "ALTER TABLE alter_items DROP CONSTRAINT uq_alter_items_name_price",
                     "ALTER TABLE alter_items DROP CONSTRAINT one_name"])

      alter_statements(mysql_items, CQL::Adapter::MySql) do
        add_unique :name
        remove_unique :name
      end.should eq(["ALTER TABLE alter_items ADD CONSTRAINT uq_alter_items_name UNIQUE (name)",
                     "ALTER TABLE alter_items DROP INDEX uq_alter_items_name"])
    end

    it "follows the change in the table's declaration" do
      table = pg_items
      alter_statements(table, CQL::Adapter::Postgres) { add_unique [:name, :price] }
      table.unique_constraints.map(&.columns).should eq([[:name, :price]])
      alter_statements(table, CQL::Adapter::Postgres) { remove_unique [:name, :price] }
      table.unique_constraints.should be_empty
    end

    it "refuses to guess the name of a constraint the table declares without one" do
      table = pg_items
      table.unique [:name, :price]
      table.check "price > 0"
      expect_raises(CQL::Error, /remove_unique name:/) { alter_statements(table, CQL::Adapter::Postgres) { remove_unique [:name, :price] } }
      expect_raises(CQL::Error, /remove_check name:/) { alter_statements(table, CQL::Adapter::Postgres) { remove_check "price > 0" } }
    end

    it "drops a unique constraint as an index on CockroachDB, which refuses DROP CONSTRAINT for one" do
      alter = CQL::AlterTable.new(cockroach_items, cockroach_items.schema)
      alter.add_unique :name
      alter.remove_unique :name
      alter.rename_index :idx_alter_items_name, :by_name
      generator = Expression::Generator.new(CQL::Adapter::CockroachDB)
      alter.statements(generator).should eq(["ALTER TABLE alter_items ADD CONSTRAINT uq_alter_items_name UNIQUE (name)",
                                             "DROP INDEX alter_items@uq_alter_items_name CASCADE",
                                             "ALTER INDEX idx_alter_items_name RENAME TO by_name"])
      # Undoing add_unique drops it the same way.
      alter.inverse_statements(generator)[-1].should eq("DROP INDEX alter_items@uq_alter_items_name CASCADE")
    end

    it "is refused on SQLite, which points to a unique index" do
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /add_index with unique: true/) do
        alter_statements(sqlite_items, CQL::Adapter::SQLite) { add_unique :name }
      end
    end

    it "refuses a column name that is not an identifier" do
      expect_raises(Exception, /column name/) do
        alter_statements(pg_items, CQL::Adapter::Postgres) { add_unique [:"name) --"], name: :u }
      end
    end
  end

  describe "#change_default" do
    it "sets a literal, escaped, drops the default with nil, and knows the current time" do
      {pg_items => CQL::Adapter::Postgres, mysql_items => CQL::Adapter::MySql}.each do |table, adapter|
        alter_statements(table, adapter) do
          change_default :price, to: 5
          change_default :name, to: "it's"
          change_default :price, to: nil
        end.should eq(["ALTER TABLE alter_items ALTER COLUMN price SET DEFAULT 5",
                       "ALTER TABLE alter_items ALTER COLUMN name SET DEFAULT 'it''s'",
                       "ALTER TABLE alter_items ALTER COLUMN price DROP DEFAULT"])
      end
      alter_statements(pg_items, CQL::Adapter::Postgres) { change_default :seen_at, to: "CURRENT_TIMESTAMP" }
        .should eq(["ALTER TABLE alter_items ALTER COLUMN seen_at SET DEFAULT CURRENT_TIMESTAMP"])
    end

    it "declares the new default and leaves the earlier column object as it was" do
      table = pg_items
      before = table.columns[:price]
      alter_statements(table, CQL::Adapter::Postgres) { change_default :price, to: 9 }
      table.columns[:price].default.should eq(9)
      before.default.should eq(1)
    end

    it "is refused on SQLite and for a column the schema does not declare" do
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /default/) { alter_statements(sqlite_items, CQL::Adapter::SQLite) { change_default :price, to: 2 } }
      expect_raises(CQL::Error, /alter_items has no column nope for change_default/) do
        alter_statements(pg_items, CQL::Adapter::Postgres) { change_default :nope, to: 2 }
      end
    end
  end

  describe "#change_null" do
    it "sets and drops NOT NULL on PostgreSQL and CockroachDB" do
      {pg_items => CQL::Adapter::Postgres, cockroach_items => CQL::Adapter::CockroachDB}.each do |table, adapter|
        alter_statements(table, adapter) do
          change_null :name, true
          change_null :seen_at, false
        end.should eq(["ALTER TABLE alter_items ALTER COLUMN name DROP NOT NULL",
                       "ALTER TABLE alter_items ALTER COLUMN seen_at SET NOT NULL"])
      end
    end

    it "fills NULL rows first when given a default, as an escaped literal" do
      alter_statements(pg_items, CQL::Adapter::Postgres) { change_null :name, false, default: "n'a" }
        .should eq(["UPDATE alter_items SET name = 'n''a' WHERE name IS NULL",
                    "ALTER TABLE alter_items ALTER COLUMN name SET NOT NULL"])
      expect_raises(ArgumentError, /takes no default/) do
        alter_statements(pg_items, CQL::Adapter::Postgres) { change_null :name, true, default: "x" }
      end
    end

    it "writes Bool, Time, backslash and current-time fill values the dialect's way" do
      alter_statements(pg_items, CQL::Adapter::Postgres) do
        change_null :seen_at, false, default: Time.utc(2024, 1, 2, 3, 4, 5)
        change_null :seen_at, false, default: "current_timestamp"
        change_null :name, false, default: "a\\b"
        change_null :price, false, default: true
      end.select(&.starts_with?("UPDATE")).should eq([
        "UPDATE alter_items SET seen_at = '2024-01-02 03:04:05.000' WHERE seen_at IS NULL",
        "UPDATE alter_items SET seen_at = CURRENT_TIMESTAMP WHERE seen_at IS NULL",
        "UPDATE alter_items SET name = E'a\\\\b' WHERE name IS NULL",
        "UPDATE alter_items SET price = TRUE WHERE price IS NULL",
      ])
      alter_statements(mysql_items, CQL::Adapter::MySql) do
        change_null :name, false, default: "a\\b'c"
        change_null :seen_at, false, default: "CURRENT_TIMESTAMP"
      end.select(&.starts_with?("UPDATE")).should eq([
        "UPDATE alter_items SET name = 'a\\\\b''c' WHERE name IS NULL",
        "UPDATE alter_items SET seen_at = NOW(3) WHERE seen_at IS NULL",
      ])
    end

    it "refuses a value with no literal" do
      expect_raises(ArgumentError, /Bytes/) { alter_statements(pg_items, CQL::Adapter::Postgres) { change_null :name, false, default: Bytes[1, 2] } }
      expect_raises(ArgumentError, /literal/) { alter_statements(pg_items, CQL::Adapter::Postgres) { change_default :price, to: Float64::NAN } }
    end

    it "restates the column on MySQL" do
      alter_statements(mysql_items, CQL::Adapter::MySql) do
        change_null :name, true
        change_null :price, true
        change_null :seen_at, false
      end.should eq(["ALTER TABLE alter_items MODIFY COLUMN name VARCHAR(255)",
                     "ALTER TABLE alter_items MODIFY COLUMN price INT DEFAULT 1",
                     "ALTER TABLE alter_items MODIFY COLUMN seen_at DATETIME(3) NOT NULL"])
    end

    it "declares the change" do
      table = pg_items
      alter_statements(table, CQL::Adapter::Postgres) { change_null :name, true }
      table.columns[:name].null?.should be_true
    end

    it "is refused on SQLite" do
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /NULL/) { alter_statements(sqlite_items, CQL::Adapter::SQLite) { change_null :name, true } }
    end
  end

  describe "#rename_index" do
    it "renames with the dialect's statement and in the declaration" do
      table = pg_items
      alter_statements(table, CQL::Adapter::Postgres) { rename_index :idx_alter_items_name, :by_name }
        .should eq(["ALTER INDEX idx_alter_items_name RENAME TO by_name"])
      table.indexes.map(&.index_name).should eq(["by_name"])

      alter_statements(mysql_items, CQL::Adapter::MySql) { rename_index "idx_alter_items_name", "by_name" }
        .should eq(["ALTER TABLE alter_items RENAME INDEX idx_alter_items_name TO by_name"])
    end

    it "takes the old name with its schema, and moves a column's index with it" do
      table = pg_items
      alter = CQL::AlterTable.new(table, table.schema)
      alter.add_column :sku, String, null: true, index: true
      table.indexes << table.columns[:sku].index?.not_nil!
      before = table.columns[:sku]
      alter.rename_index "idx_alter_items_sku", :by_sku
      table.columns[:sku].index?.try(&.index_name).should eq("by_sku")
      before.index?.try(&.index_name).should eq("idx_alter_items_sku")

      alter_statements(pg_items, CQL::Adapter::Postgres) { rename_index "app.idx_alter_items_name", :by_name }
        .should eq(["ALTER INDEX app.idx_alter_items_name RENAME TO by_name"])
    end

    it "is refused on SQLite and for a name that is not an identifier" do
      expect_raises(CQL::SQLiteUnsupportedFeatureError, /renaming an index/) do
        alter_statements(sqlite_items, CQL::Adapter::SQLite) { rename_index :idx_alter_items_name, :by_name }
      end
      expect_raises(Exception, /index name/) do
        alter_statements(pg_items, CQL::Adapter::Postgres) { rename_index :idx_alter_items_name, "x; DROP TABLE t" }
      end
    end
  end

  describe "with quoted identifiers" do
    it "quotes every table, column, constraint and index name" do
      quoted = ->(table : CQL::Table, adapter : CQL::Adapter) do
        alter = CQL::AlterTable.new(table, table.schema)
        alter.add_check "price > 0", name: :price_positive
        alter.remove_check name: :price_positive
        alter.add_unique [:name, :price]
        alter.remove_unique [:name, :price]
        alter.change_default :price, to: 5
        alter.change_null :name, false, default: "x"
        alter.rename_index :idx_alter_items_name, :by_name
        alter.statements(Expression::Generator.new(adapter, quote_identifiers: true))
      end

      quoted.call(pg_items, CQL::Adapter::Postgres).should eq([
        %(ALTER TABLE "alter_items" ADD CONSTRAINT "price_positive" CHECK (price > 0)),
        %(ALTER TABLE "alter_items" DROP CONSTRAINT "price_positive"),
        %(ALTER TABLE "alter_items" ADD CONSTRAINT "uq_alter_items_name_price" UNIQUE ("name", "price")),
        %(ALTER TABLE "alter_items" DROP CONSTRAINT "uq_alter_items_name_price"),
        %(ALTER TABLE "alter_items" ALTER COLUMN "price" SET DEFAULT 5),
        %(UPDATE "alter_items" SET "name" = 'x' WHERE "name" IS NULL),
        %(ALTER TABLE "alter_items" ALTER COLUMN "name" SET NOT NULL),
        %(ALTER INDEX "idx_alter_items_name" RENAME TO "by_name"),
      ])
    end
  end

  describe "when a change is refused" do
    it "leaves the declaration as it was, also where DDL has no transaction" do
      table = mysql_items
      expect_raises(CQL::MySqlUnsupportedFeatureError) do
        table.schema.alter(:alter_items) do
          add_unique :name
          add_check "price > 0"
        end
      end
      table.unique_constraints.should be_empty
      table.check_constraints.should be_empty
    end
  end

  describe "on a live PostgreSQL" do
    it "applies each change, and a rollback restores the declaration" do
      require_postgres!
      schema = CQL::Schema.new(:alter_constraints_live, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP TABLE IF EXISTS alter_items")
        table = alter_items_table(schema)
        table.create!
        schema.exec("INSERT INTO alter_items (name, price, seen_at) VALUES ('a', 3, NULL)")
        db = schema.database

        schema.alter :alter_items do
          add_check "price > 0"
          add_unique [:name, :price]
          change_default :price, to: 7
          change_null :name, true
          change_null :seen_at, false, default: Time.utc(2024, 1, 2)
          rename_index :idx_alter_items_name, :alter_items_by_name
        end

        db.checks(:alter_items).map(&.condition).should eq(["(price > 0)"])
        db.unique_constraints(:alter_items).map(&.columns).should eq([["name", "price"]])
        live = db.table(:alter_items)
        live.column(:price).try(&.default).should eq("7")
        live.column(:name).try(&.null?).should be_true
        live.column(:seen_at).try(&.null?).should be_false
        db.index?(:alter_items, name: "alter_items_by_name").should be_true
        schema.exec_query(&.query_one("SELECT seen_at FROM alter_items", as: Time)).should eq(Time.utc(2024, 1, 2))

        schema.alter :alter_items do
          remove_check "price > 0"
          remove_unique [:name, :price]
          change_default :price, to: nil
        end
        db.checks(:alter_items).should be_empty
        db.unique_constraints(:alter_items).should be_empty
        db.table(:alter_items).column(:price).try(&.default).should be_nil

        expect_raises(Exception) do
          schema.alter :alter_items do
            add_check "price > 0", name: :kept_out
            change_null :name, false
            rename_index :alter_items_by_name, :again
            add_check "price < 0", name: :fails_on_the_row
          end
        end
        table.check_constraints.should be_empty
        table.columns[:name].null?.should be_true
        table.indexes.map(&.index_name).should eq(["alter_items_by_name"])
        db.checks(:alter_items).should be_empty
      ensure
        schema.exec("DROP TABLE IF EXISTS alter_items")
        schema.close
      end
    end
  end
end
