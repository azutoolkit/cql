require "../spec_helper"

private def composite_key_schema(adapter : CQL::Adapter, name : Symbol, quote : Bool = false) : CQL::Schema
  uri = adapter.sq_lite? ? "sqlite3://%3Amemory%3A?initial_pool_size=0" : "postgres://localhost:1/none?initial_pool_size=0"
  source = adapter.my_sql? ? CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")) : nil
  schema = source ? CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter, source: source) : CQL::Schema.new(name, uri, adapter, quote_identifiers: quote)
  schema.table :order_lines do
    bigint :order_id
    integer :line
    text :sku, null: true
    primary_key [:order_id, :line]
  end
  schema
end

private def composite_key_table(name : Symbol, &) : CQL::Table
  schema = CQL::Schema.new(name, "sqlite3://%3Amemory%3A?initial_pool_size=0", CQL::Adapter::SQLite)
  table = CQL::Table.new(:pairs, schema)
  with table yield
  table
end

describe "a composite primary key" do
  it "is one table constraint after the columns, in key order, on every database" do
    {
      CQL::Adapter::Postgres    => "CREATE TABLE IF NOT EXISTS order_lines (order_id BIGINT NOT NULL, line INTEGER NOT NULL, sku VARCHAR, PRIMARY KEY (order_id, line))",
      CQL::Adapter::CockroachDB => "CREATE TABLE IF NOT EXISTS order_lines (order_id BIGINT NOT NULL, line INT4 NOT NULL, sku VARCHAR, PRIMARY KEY (order_id, line))",
      CQL::Adapter::MySql       => "CREATE TABLE IF NOT EXISTS order_lines (order_id BIGINT NOT NULL, line INT NOT NULL, sku VARCHAR(255), PRIMARY KEY (order_id, line))",
      CQL::Adapter::SQLite      => "CREATE TABLE IF NOT EXISTS order_lines (order_id BIGINT NOT NULL, line INTEGER NOT NULL, sku TEXT, PRIMARY KEY (order_id, line))",
    }.each do |adapter, sql|
      table = composite_key_schema(adapter, :"composite_#{adapter.to_s.downcase}").tables[:order_lines]
      table.create_statements.should eq([sql])
    end
  end

  it "quotes the key's columns when the schema quotes identifiers" do
    table = composite_key_schema(CQL::Adapter::Postgres, :composite_quoted, quote: true).tables[:order_lines]
    table.create_statements.first.should contain(%(PRIMARY KEY ("order_id", "line")))
  end

  it "is read back from the declaration, which has no single key column" do
    table = composite_key_schema(CQL::Adapter::SQLite, :composite_declared).tables[:order_lines]
    table.composite_primary_key.should eq(%i[order_id line])
    table.primary_key.should be_nil
  end

  it "makes its columns required" do
    table = composite_key_table(:composite_required) do
      integer :x, null: true
      integer :y
      primary_key [:x, :y]
    end
    table.columns[:x].null?.should be_false
    table.create_statements.first.should contain("x INTEGER NOT NULL")
  end

  it "refuses one column, a repeated column and an undeclared column" do
    expect_raises(ArgumentError, "declared with primary: primary :x, Type") do
      composite_key_table(:composite_one) { integer :x; primary_key [:x] }
    end
    expect_raises(ArgumentError, "names a column twice: x, x") do
      composite_key_table(:composite_twice) { integer :x; primary_key [:x, :x] }
    end
    error = expect_raises(CQL::UnknownColumnError) do
      composite_key_table(:composite_unknown) { integer :x; primary_key [:x, :z] }
    end
    error.column.should eq("z")
  end

  it "refuses a second primary key, whichever comes first" do
    expect_raises(ArgumentError, "already has the primary key (id)") do
      composite_key_table(:composite_after_primary) do
        primary :id, Int64
        integer :x
        primary_key [:id, :x]
      end
    end
    expect_raises(ArgumentError, "already has the primary key (x, y)") do
      composite_key_table(:composite_before_primary) do
        integer :x
        integer :y
        primary_key [:x, :y]
        primary :id, Int64
      end
    end
    expect_raises(ArgumentError, "already has the primary key (x, y)") do
      composite_key_table(:composite_twice_over) do
        integer :x
        integer :y
        primary_key [:x, :y]
        primary_key [:y, :x]
      end
    end
  end

  it "is what a foreign key without columns points at" do
    schema = composite_key_schema(CQL::Adapter::Postgres, :composite_referenced)
    notes = schema.table :line_notes do
      primary :id, Int64
      bigint :order_id
      integer :line
      foreign_key [:order_id, :line], references: :order_lines
    end
    notes.foreign_keys.first.references_columns.should eq(%i[order_id line])
  end

  it "refuses a foreign key of one column to it, and a key column that is no plain identifier" do
    schema = composite_key_schema(CQL::Adapter::Postgres, :composite_mismatch)
    expect_raises(ArgumentError, "must match number of referenced columns (order_id, line)") do
      schema.table :line_tags do
        bigint :order_id
        foreign_key :order_id, references: :order_lines
      end
    end

    odd = schema.table :odd_keys do
      integer :"a b"
      integer :c
      primary_key [:"a b", :c]
    end
    expect_raises(ArgumentError, /Invalid column name/) { odd.create_statements }
  end

  it "has no single key for last_insert_id, which says what to call instead" do
    schema = composite_key_schema(CQL::Adapter::SQLite, :composite_last_id)
    insert = schema.insert.into(:order_lines).values(order_id: 1_i64, line: 1)
    error = expect_raises(ArgumentError) { insert.last_insert_id }
    error.message.to_s.should contain("composite primary key (order_id, line), so last_insert_id has no single key")
    expect_raises(ArgumentError, "returning_primary_key_sql has no single key") { insert.returning_primary_key_sql }
  end

  it "is refused as the table of a model that maps one key column" do
    schema = composite_key_schema(CQL::Adapter::SQLite, :composite_model)
    error = expect_raises(CQL::ActiveRecord::SchemaMappingError) do
      CQL::ActiveRecord::SchemaValidator.validate_model!("OrderLine", schema, :order_lines, {"id" => "Int64 | ::Nil"}, primary_key: :order_id)
    end
    error.message.to_s.should contain("declares the composite primary key (order_id, line), and the model maps one key column")
    error.message.to_s.should contain("primary_key: [:order_id, :line]")
  end

  it "maps a model keyed on every column of the key, checking each column against its own property" do
    schema = composite_key_schema(CQL::Adapter::SQLite, :composite_model_ok)
    getters = {"id" => "Tuple(Int64, Int32) | ::Nil", "order_id" => "Int64", "line" => "Int32"}
    CQL::ActiveRecord::SchemaValidator.validate_model!("OrderLine", schema, :order_lines, getters, primary_key: [:order_id, :line])

    error = expect_raises(CQL::ActiveRecord::SchemaMappingError) do
      CQL::ActiveRecord::SchemaValidator.validate_model!("OrderLine", schema, :order_lines, getters.merge({"line" => "String"}), primary_key: [:order_id, :line])
    end
    error.message.to_s.should contain("`order_lines.line`")
  end

  it "refuses a model whose key columns differ from the table's, in set or order" do
    schema = composite_key_schema(CQL::Adapter::SQLite, :composite_model_other)
    [[:line, :order_id], [:order_id]].each do |key|
      error = expect_raises(CQL::ActiveRecord::SchemaMappingError) do
        CQL::ActiveRecord::SchemaValidator.validate_model!("OrderLine", schema, :order_lines, {} of String => String, primary_key: key)
      end
      error.message.to_s.should contain("declares primary key (order_id, line), but the model maps (#{key.join(", ")})")
    end
  end

  it "follows a renamed column and goes with a dropped one in the declaration" do
    schema = composite_key_schema(CQL::Adapter::Postgres, :composite_altered)
    table = schema.tables[:order_lines]
    alter_table = CQL::AlterTable.new(table, schema)
    alter_table.rename_column :line, :position
    table.composite_primary_key.should eq(%i[order_id position])

    restore = table.declaration_snapshot
    alter_table.remove_column :position
    table.composite_primary_key.should be_nil
    restore.call
    table.composite_primary_key.should eq(%i[order_id position])
  end

  it "is kept by a copy of the declaration" do
    schema = composite_key_schema(CQL::Adapter::SQLite, :composite_copied)
    copy = schema.tables[:order_lines].copy_declaration(schema)
    copy.composite_primary_key.should eq(%i[order_id line])
    copy.create_statements.should eq(schema.tables[:order_lines].create_statements)
  end

  it "is enforced and read back on SQLite, and dumps to the lines that declared it" do
    uri = spec_sqlite_uri("composite_key_#{Random::Secure.hex(4)}.db")
    schema = CQL::Schema.new(:composite_live, uri, CQL::Adapter::SQLite)
    begin
      schema.table :order_lines do
        bigint :order_id
        integer :line
        text :sku, null: true
        primary_key [:order_id, :line]
      end
      schema.order_lines.create!
      schema.database.primary_key(:order_lines).should eq(%w[order_id line])

      schema.insert.into(:order_lines).values(order_id: 1_i64, line: 1, sku: "a").commit
      schema.insert.into(:order_lines).values(order_id: 1_i64, line: 2, sku: "b").commit
      expect_raises(Exception, /UNIQUE|constraint/i) do
        schema.insert.into(:order_lines).values(order_id: 1_i64, line: 2, sku: "c").commit
      end

      dump = CQL::SchemaDump.open(schema, &.generate_schema_content(:CompositeDB, :composite_db))
      dump.should contain(<<-CRYSTAL)
          table :order_lines do
            bigint :order_id
            integer :line
            text :sku, null: true
            primary_key [:order_id, :line]
          end
        CRYSTAL
    ensure
      begin
        schema.close
      rescue SQLite3::Exception
      end
      File.delete?(uri.lchop("sqlite3://"))
    end
  end

  it "dumps a key whose columns SQLite lets be null as required columns" do
    uri = spec_sqlite_uri("composite_key_null_#{Random::Secure.hex(4)}.db")
    DB.open(uri, &.exec("CREATE TABLE pairs (x TEXT, y TEXT, PRIMARY KEY (x, y))"))
    dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, uri)
    begin
      dump = dumper.generate_schema_content(:PairsDB, :pairs_db)
      dump.should contain("    text :x\n    text :y\n    primary_key [:x, :y]\n")
    ensure
      dumper.close
      File.delete?(uri.lchop("sqlite3://"))
    end
  end

  it "is created, enforced and read back on a live PostgreSQL" do
    require_postgres!
    schema = CQL::Schema.new(:composite_live_pg, postgres_database_url, CQL::Adapter::Postgres)
    begin
      schema.exec("DROP TABLE IF EXISTS composite_notes, composite_lines")
      schema.table :composite_lines do
        bigint :order_id
        integer :line
        primary_key [:order_id, :line]
      end
      schema.table :composite_notes do
        primary :id, Int64
        bigint :order_id
        integer :line
        foreign_key [:order_id, :line], references: :composite_lines
      end
      schema.composite_lines.create!
      schema.composite_notes.create!
      db = schema.database
      db.primary_key(:composite_lines).should eq(%w[order_id line])
      db.foreign_keys(:composite_notes).map(&.references_columns).should eq([%w[order_id line]])

      schema.insert.into(:composite_lines).values(order_id: 1_i64, line: 1).commit
      expect_raises(Exception, /duplicate key/) do
        schema.insert.into(:composite_lines).values(order_id: 1_i64, line: 1).commit
      end
      CQL::SchemaDump.open(schema, &.generate_schema_content(:CompositeDB, :composite_db))
        .should contain("    bigint :order_id\n    integer :line\n    primary_key [:order_id, :line]\n")
    ensure
      schema.exec("DROP TABLE IF EXISTS composite_notes, composite_lines")
      schema.close
    end
  end
end
