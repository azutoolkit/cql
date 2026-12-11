require "../spec_helper"
require "../../src/cql/decimal"
require "../../src/postgres"
require "../support/helpers/snippets"

private macro decimal_columns
  primary :id, Int64, auto_increment: true
  text :name
  decimal :price, precision: 50, scale: 20
  decimal :discount, precision: 5, scale: 4, null: true
end

DecimalSqliteDB = CQL::Schema.define(:decimal_sqlite, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("decimal.db")) do
  table(:dec_products) { decimal_columns }
end

DecimalPostgresDB = CQL::Schema.define(
  :decimal_postgres,
  adapter: postgres_available? ? CQL::Adapter::Postgres : CQL::Adapter::SQLite,
  uri: postgres_available? ? postgres_database_url : spec_sqlite_uri("decimal_pg_fallback.db")
) do
  table(:dec_products_pg) { decimal_columns }
end

private DECIMAL_ENGINE_URL = postgres_database_url.starts_with?("postgres") ? postgres_database_url : "postgres://localhost:1/none"

# Built without connecting, so an unreachable server leaves its examples pending.
DecimalEngineDB = CQL::Schema.define(:decimal_engine, DECIMAL_ENGINE_URL, CQL::Adapter::Postgres,
  source: CQL::Postgres::EngineSource.new(
    CQL::Postgres::AsyncEngine.new(CQL::Postgres::Pool.new(CQL::Postgres::Config.parse(DECIMAL_ENGINE_URL)), CQL::Adapter::Postgres))) do
  table(:dec_products_engine) { decimal_columns }
end

# Never connects: only what a model would bind is asked of it.
DecimalMysqlDB = CQL::Schema.define(:decimal_mysql, "mysql://localhost/cql_spec", CQL::Adapter::MySql,
  source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0"))) do
  table(:dec_products) { decimal_columns }
end

private macro decimal_model(name, schema, table)
  class {{name}}
    include CQL::ActiveRecord::Model(Int64)
    include CQL::ActiveRecord::DirtyTracking

    db_context schema: {{schema}}, table: {{table}}

    property name : String = ""
    property price : BigDecimal = BigDecimal.new(0)
    property discount : BigDecimal? = nil

    def initialize(@name : String, @price : BigDecimal, @discount : BigDecimal? = nil)
    end
  end
end

decimal_model DecimalSqliteProduct, DecimalSqliteDB, :dec_products
decimal_model DecimalPostgresProduct, DecimalPostgresDB, :dec_products_pg
decimal_model DecimalEngineProduct, DecimalEngineDB, :dec_products_engine
decimal_model DecimalMysqlProduct, DecimalMysqlDB, :dec_products

# Without dirty tracking: every column is written on update.
class DecimalPlainProduct
  include CQL::ActiveRecord::Model(Int64)

  db_context schema: DecimalSqliteDB, table: :dec_products

  property name : String
  property price : BigDecimal
  property discount : BigDecimal?

  def initialize(@name : String, @price : BigDecimal, @discount : BigDecimal? = nil)
  end
end

private def big(text : String) : BigDecimal
  BigDecimal.new(text)
end

private def decimal_schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
  schema = case adapter
           in .sq_lite?
             CQL::Schema.new(name, "sqlite3://%3Amemory%3A?initial_pool_size=0", adapter)
           in .my_sql?
             CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter,
               source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
           in .postgres?, .cockroach_db?
             CQL::Schema.new(name, "postgres://localhost:1/none?initial_pool_size=0", adapter)
           end
  schema.table :dec_items do
    primary :id, Int64
    decimal :price, precision: 10, scale: 2
    decimal :weight, precision: 8, null: true
    decimal :ratio, null: true, default: "0.5", comment: "of the whole"
  end
  schema
end

private def decimal_alter(schema : CQL::Schema, &) : CQL::AlterTable
  alter_table = CQL::AlterTable.new(schema.tables[:dec_items], schema)
  with alter_table yield
  alter_table
end

private def with_decimal_sqlite(name : Symbol, &)
  db_file = File.join(Dir.tempdir, "cql_decimal_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(name, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    yield schema
  ensure
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

private LONG_DECIMAL = "1234567890123456789012345.12345678901234567"

describe "decimal columns" do
  describe "in a table block" do
    it "is NUMERIC on PostgreSQL, CockroachDB and SQLite" do
      [CQL::Adapter::Postgres, CQL::Adapter::CockroachDB, CQL::Adapter::SQLite].each do |adapter|
        sql = decimal_schema(adapter, :"decimal_table_#{adapter.to_s.downcase}").dec_items.create_sql
        sql.should contain("price NUMERIC(10, 2) NOT NULL")
        sql.should contain("weight NUMERIC(8)")
        sql.should contain("ratio NUMERIC DEFAULT '0.5'")
      end
    end

    it "is DECIMAL on MySQL, with the comment in the definition" do
      sql = decimal_schema(CQL::Adapter::MySql, :decimal_table_mysql).dec_items.create_sql
      sql.should contain("price DECIMAL(10, 2) NOT NULL")
      sql.should contain("weight DECIMAL(8)")
      sql.should contain("ratio DECIMAL DEFAULT '0.5' COMMENT 'of the whole'")
    end

    it "refuses a size that makes no decimal" do
      schema = decimal_schema(CQL::Adapter::Postgres, :decimal_refusals)
      expect_raises(ArgumentError, "precision: must be 1 or more for the decimal bad, got 0") do
        schema.table(:dec_bad_a) { decimal :bad, precision: 0 }
      end
      expect_raises(ArgumentError, "scale: needs precision: for the decimal bad") do
        schema.table(:dec_bad_b) { decimal :bad, scale: 2 }
      end
      expect_raises(ArgumentError, "scale: must be between 0 and precision (4) for the decimal bad, got 5") do
        schema.table(:dec_bad_c) { decimal :bad, precision: 4, scale: 5 }
      end
      expect_raises(ArgumentError, "scale: must be between 0 and precision (4) for the decimal bad, got -1") do
        schema.table(:dec_bad_d) { decimal :bad, precision: 4, scale: -1 }
      end
    end
  end

  describe "in an alter block" do
    it "adds and removes a decimal named CQL::Decimal or BigDecimal, each undoing the other" do
      schema = decimal_schema(CQL::Adapter::Postgres, :decimal_alter_pg)
      alter_table = decimal_alter(schema) do
        add_column :tax, CQL::Decimal, precision: 6, scale: 3, null: false, default: "0"
        add_column :fee, BigDecimal, precision: 12, scale: 2, comment: "per order"
        remove_column :price, BigDecimal, precision: 10, scale: 2, null: false
      end
      generator = schema.new_generator
      alter_table.statements(generator).should eq([
        "ALTER TABLE dec_items ADD COLUMN tax NUMERIC(6, 3) DEFAULT '0' NOT NULL",
        "ALTER TABLE dec_items ADD COLUMN fee NUMERIC(12, 2)",
        "COMMENT ON COLUMN dec_items.fee IS 'per order'",
        "ALTER TABLE dec_items DROP COLUMN price",
      ])
      alter_table.inverse_statements(generator).should eq([
        "ALTER TABLE dec_items ADD COLUMN price NUMERIC(10, 2) NOT NULL",
        "COMMENT ON COLUMN dec_items.fee IS NULL",
        "ALTER TABLE dec_items DROP COLUMN fee",
        "ALTER TABLE dec_items DROP COLUMN tax",
      ])
      schema.dec_items.columns[:fee].should be_a(CQL::DecimalColumn(String))
    end

    it "writes DECIMAL on MySQL and NUMERIC on SQLite" do
      mysql = decimal_schema(CQL::Adapter::MySql, :decimal_alter_mysql)
      decimal_alter(mysql) { add_column :tax, CQL::Decimal, precision: 6, scale: 3 }.statements(mysql.new_generator).should eq([
        "ALTER TABLE dec_items ADD COLUMN tax DECIMAL(6, 3)",
      ])
      sqlite = decimal_schema(CQL::Adapter::SQLite, :decimal_alter_sqlite)
      decimal_alter(sqlite) { add_column :tax, CQL::Decimal, precision: 6, scale: 3 }.statements(sqlite.new_generator).should eq([
        "ALTER TABLE dec_items ADD COLUMN tax NUMERIC(6, 3)",
      ])
    end

    it "keeps the size when MySQL restates the column" do
      schema = decimal_schema(CQL::Adapter::MySql, :decimal_rename_mysql)
      statements = decimal_alter(schema) { change_null :weight, false }.statements(schema.new_generator)
      statements.should eq(["ALTER TABLE dec_items MODIFY COLUMN weight DECIMAL(8) NOT NULL"])
    end

    it "refuses a bad size" do
      schema = decimal_schema(CQL::Adapter::Postgres, :decimal_alter_refusal)
      expect_raises(ArgumentError, "scale: needs precision: for the decimal tax") do
        decimal_alter(schema) { add_column :tax, CQL::Decimal, scale: 2 }
      end
    end
  end

  describe "the text of a decimal" do
    it "is plain, without exponent or trailing zeros" do
      {
        "1e-10" => "0.0000000001", "-0.5" => "-0.5", "100" => "100", "1e3" => "1000", "1.50" => "1.5",
        "0" => "0", "0.000" => "0", "-12.0340" => "-12.034", LONG_DECIMAL => LONG_DECIMAL,
      }.each do |input, text|
        CQL::Decimal.text(big(input)).should eq(text)
      end
    end

    it "knows what a 64-bit float hands back as written" do
      %w[0.1 0.3 19.99 123456789012345 -0.000000123456789012345 1000000000000000000000 0.30000000000000004 0.3333333333333333].each do |text|
        CQL::Decimal.float_exact?(text).should be_true
      end
      ["12345678901234567", "0.12345678901234567891", LONG_DECIMAL, "1#{"0" * 400}"].each do |text|
        CQL::Decimal.float_exact?(text).should be_false
      end
    end

    it "reads what the drivers hand back" do
      CQL::Decimal.read(nil).should be_nil
      CQL::Decimal.read("19.99").should eq(big("19.99"))
      CQL::Decimal.read(7_i64).should eq(big("7"))
      CQL::Decimal.read(0.3).should eq(big("0.3"))
      CQL::Decimal.read(1.0e21).should eq(big("1e21"))
      CQL::Decimal.read(big("2.5")).should eq(big("2.5"))
      expect_raises(CQL::Error, %(Cannot read "abc" (String) as a decimal)) { CQL::Decimal.read("abc") }
    end
  end

  describe "the size of a declared type" do
    it "is read from NUMERIC and DECIMAL, and nil for anything else" do
      CQL::SchemaDump::Inspector.decimal_size("NUMERIC(10, 2)").should eq({10, 2})
      CQL::SchemaDump::Inspector.decimal_size("decimal(8)").should eq({8, nil})
      CQL::SchemaDump::Inspector.decimal_size("NUMERIC").should eq({nil, nil})
      CQL::SchemaDump::Inspector.decimal_size("decimal(10,2) unsigned").should eq({10, 2})
      CQL::SchemaDump::Inspector.decimal_size("INTEGER").should be_nil
      CQL::SchemaDump::Inspector.decimal_size("VARCHAR(10)").should be_nil
    end
  end

  describe "in a model on SQLite" do
    before_each do
      DecimalSqliteDB.exec("DROP TABLE IF EXISTS dec_products")
      DecimalSqliteDB.dec_products.create!
    end

    after_all { DecimalSqliteDB.exec("DROP TABLE IF EXISTS dec_products") }

    it "keeps 0.1 + 0.2 as 0.3" do
      product = DecimalSqliteProduct.new("sum", big("0.1") + big("0.2"), big("0.0125"))
      product.save!
      found = DecimalSqliteProduct.find!(product.id.not_nil!)
      found.price.should eq(big("0.3"))
      found.discount.should eq(big("0.0125"))
      found.price.should be_a(BigDecimal)
    end

    it "reads a nil decimal, a whole number and a very large one" do
      DecimalSqliteProduct.new("whole", big("42")).save!
      DecimalSqliteProduct.new("large", big("1e21")).save!
      DecimalSqliteProduct.order(:id).all.map { |product| {product.price, product.discount} }.should eq([
        {big("42"), nil}, {big("1e21"), nil},
      ])
    end

    it "orders and compares as numbers" do
      %w[9.5 10 100.25 -3].each { |price| DecimalSqliteProduct.new(price, big(price)).save! }
      DecimalSqliteProduct.order(:price).all.map(&.name).should eq(%w[-3 9.5 10 100.25])
      DecimalSqliteProduct.where { price > big("9.5") }.order(:price).all.map(&.name).should eq(%w[10 100.25])
      DecimalSqliteProduct.where(price: "9.5").all.map(&.name).should eq(["9.5"])

      cheapest = DecimalSqliteProduct.order(:price).all.first
      DecimalSqliteProduct.update!(cheapest.id.not_nil!, price: "24.50")
      DecimalSqliteProduct.find!(cheapest.id.not_nil!).price.should eq(big("24.5"))
    end

    it "updates a decimal, and equal decimals are not a change" do
      product = DecimalSqliteProduct.new("priced", big("1.50"))
      product.save!
      product = DecimalSqliteProduct.find!(product.id.not_nil!)
      product.price = big("1.5")
      product.changed?.should be_false
      product.price = big("1.75")
      product.changed?.should be_true
      product.save!
      DecimalSqliteProduct.find!(product.id.not_nil!).price.should eq(big("1.75"))
    end

    it "refuses a value SQLite would round, when it is written" do
      product = DecimalSqliteProduct.new("long", big(LONG_DECIMAL))
      product.changed?.should be_true
      product.attributes[:price].should eq(LONG_DECIMAL)
      error = expect_raises(CQL::SQLiteUnsupportedFeatureError, "neither a 64-bit integer nor a 64-bit float holds exactly") { product.save! }
      error.message.to_s.should contain("use PostgreSQL")
      DecimalSqliteProduct.count.should eq(0)

      saved = DecimalSqliteProduct.new("short", big("1"))
      saved.save!
      saved.price = big(LONG_DECIMAL)
      expect_raises(CQL::SQLiteUnsupportedFeatureError) { saved.save! }
      DecimalSqliteProduct.find!(saved.id.not_nil!).price.should eq(big("1"))
    end

    it "refuses it on a model without dirty tracking too, and reads a partial row" do
      plain = DecimalPlainProduct.new("plain", big("7.25"), big("0.5"))
      plain.save!
      plain.price = big(LONG_DECIMAL)
      expect_raises(CQL::SQLiteUnsupportedFeatureError) { plain.save! }
      plain.price = big("8")
      plain.save!
      DecimalPlainProduct.find!(plain.id.not_nil!).price.should eq(big("8"))
      DecimalPlainProduct.select(:id, :price).all.map(&.price).should eq([big("8")])
    end

    it "reads an aggregate as a decimal" do
      DecimalPlainProduct.new("a", big("1.5")).save!
      DecimalPlainProduct.new("b", big("2.25")).save!
      DecimalPlainProduct.sum(:price, as: BigDecimal).should eq(big("3.75"))
      DecimalPlainProduct.where { price > big("2") }.min(:price, as: BigDecimal).should eq(big("2.25"))
      DecimalPlainProduct.where { price > big("9") }.max(:price, as: BigDecimal).should be_nil
      DecimalPlainProduct.sum(:id, as: Int64).should eq(3_i64)
    end

    it "binds a number on SQLite, so nothing is left to its reading of text" do
      product = DecimalSqliteProduct.new("bound", big("0.30000000000000004"), big("12"))
      {product.attributes[:price], product.attributes[:discount]}.should eq({0.30000000000000004, 12_i64})
      product.save!
      found = DecimalSqliteProduct.find!(product.id.not_nil!)
      {found.price, found.discount}.should eq({big("0.30000000000000004"), big("12")})
      found.changed?.should be_false
    end

    it "keeps what SQLite stores exactly: a whole number of 18 digits, a float's own digits, a negative" do
      %w[123456789012345678 0.30000000000000004 0.3333333333333333 -1234.5678 0.0000001].each do |text|
        product = DecimalSqliteProduct.new(text, big(text))
        product.save!
        DecimalSqliteProduct.find!(product.id.not_nil!).price.should eq(big(text))
      end
    end

    it "loads and saves a row whose decimal another program rounded" do
      product = DecimalSqliteProduct.new("third", big("1"))
      product.save!
      DecimalSqliteDB.exec("UPDATE dec_products SET price = price / 3.0")
      loaded = DecimalSqliteProduct.find!(product.id.not_nil!)
      loaded.changed?.should be_false
      loaded.name = "renamed"
      loaded.save!
      again = DecimalSqliteProduct.find!(product.id.not_nil!)
      {again.name, again.price}.should eq({"renamed", loaded.price})
    end

    it "compares with very small and very large decimals in a typed where" do
      %w[0.0000001 1000000000000000000000 5].each { |price| DecimalSqliteProduct.new(price, big(price)).save! }
      DecimalSqliteProduct.where { price < big("1e-6") }.all.map(&.name).should eq(["0.0000001"])
      DecimalSqliteProduct.where { price >= big("1e21") }.all.map(&.name).should eq(["1000000000000000000000"])
    end

    it "takes decimal text in the keyword forms of create!, insert_all and update!" do
      created = DecimalSqliteProduct.create!(name: "made", price: "2.50")
      created.price.should eq(big("2.5"))
      DecimalSqliteProduct.insert_all([{name: "bulk", price: "3.25", discount: nil}])
      DecimalSqliteProduct.where(name: "bulk").all.map(&.price).should eq([big("3.25")])
      DecimalSqliteProduct.find_by(price: "3.25").try(&.name).should eq("bulk")
      DecimalSqliteProduct.find_or_create_by(name: "found", price: "4.75").price.should eq(big("4.75"))
    end

    it "takes decimals in assignment from text and numbers" do
      product = DecimalSqliteProduct.new("assigned", big("1"))
      product.attributes({:price => "2.25", :discount => 0.5} of Symbol => DB::Any)
      {product.price, product.discount}.should eq({big("2.25"), big("0.5")})
    end
  end

  describe "in a model on MySQL" do
    it "binds the text, and refuses what the driver would round" do
      DecimalMysqlProduct.new("ok", big("19.990")).attributes[:price].should eq("19.99")
      long = DecimalMysqlProduct.new("long", big(LONG_DECIMAL))
      long.attributes[:price].should eq(LONG_DECIMAL)
      expect_raises(CQL::MySqlUnsupportedFeatureError, "the mysql shard reads DECIMAL as Float64") do
        long.ensure_exact_decimals!
      end
      DecimalMysqlProduct.new("float", big("0.3333333333333333")).ensure_exact_decimals!
    end
  end

  describe "in a model on a live PostgreSQL" do
    it "keeps every digit through crystal-pg" do
      require_postgres!
      DecimalPostgresDB.exec("DROP TABLE IF EXISTS dec_products_pg")
      DecimalPostgresDB.dec_products_pg.create!
      begin
        long = DecimalPostgresProduct.new("long", big(LONG_DECIMAL), big("0.0125"))
        long.save!
        DecimalPostgresProduct.new("sum", big("0.1") + big("0.2")).save!
        DecimalPostgresProduct.new("small", big("-3")).save!

        found = DecimalPostgresProduct.find!(long.id.not_nil!)
        {found.price, found.discount}.should eq({big(LONG_DECIMAL), big("0.0125")})
        DecimalPostgresProduct.order(:price).all.map { |product| {product.name, product.price, product.discount} }.should eq([
          {"small", big("-3"), nil}, {"sum", big("0.3"), nil}, {"long", big(LONG_DECIMAL), big("0.0125")},
        ])
        DecimalPostgresProduct.where { price > big("0.3") }.all.map(&.name).should eq(["long"])
        DecimalPostgresProduct.where { price < big("1e-7") }.all.map(&.name).should eq(["small"])
        DecimalPostgresProduct.where { price >= big(LONG_DECIMAL) }.all.map(&.name).should eq(["long"])

        DecimalPostgresProduct.sum(:price, as: BigDecimal).should eq(big(LONG_DECIMAL) + big("0.3") - big("3"))
        DecimalPostgresProduct.where { price < big("1") }.max(:price, as: BigDecimal).should eq(big("0.3"))
        DecimalPostgresProduct.where { price > big("1e40") }.avg(:price, as: BigDecimal).should be_nil

        found.price = big(LONG_DECIMAL)
        found.changed?.should be_false
        found.price = big("2.5")
        found.save!
        DecimalPostgresProduct.find!(long.id.not_nil!).price.should eq(big("2.5"))
      ensure
        DecimalPostgresDB.exec("DROP TABLE IF EXISTS dec_products_pg")
      end
    end

    it "keeps every digit through the native engine" do
      require_postgres!
      DecimalEngineDB.exec("DROP TABLE IF EXISTS dec_products_engine")
      DecimalEngineDB.dec_products_engine.create!
      begin
        long = DecimalEngineProduct.new("long", big(LONG_DECIMAL), big("0.0125"))
        long.save!
        DecimalEngineProduct.new("sum", big("0.1") + big("0.2")).save!

        found = DecimalEngineProduct.find!(long.id.not_nil!)
        {found.price, found.discount}.should eq({big(LONG_DECIMAL), big("0.0125")})
        DecimalEngineProduct.sum(:price, as: BigDecimal).should eq(big(LONG_DECIMAL) + big("0.3"))
        DecimalEngineProduct.where { price < big("1e-7") }.min(:price, as: BigDecimal).should be_nil
        DecimalEngineProduct.order(:price).all.map { |product| {product.name, product.price, product.discount} }.should eq([
          {"sum", big("0.3"), nil}, {"long", big(LONG_DECIMAL), big("0.0125")},
        ])
      ensure
        DecimalEngineDB.exec("DROP TABLE IF EXISTS dec_products_engine")
      end
    end
  end

  describe "read back" do
    it "reads and dumps a SQLite decimal" do
      with_decimal_sqlite(:decimal_dump_sqlite) do |schema|
        schema.table :dec_dumped do
          primary :id, Int64
          decimal :price, precision: 10, scale: 2
          decimal :weight, precision: 8, null: true
          decimal :ratio, null: true
        end
        schema.dec_dumped.create!

        read = schema.database.columns(:dec_dumped).map { |column| {column.name, column.type, column.precision, column.scale} }
        read.should eq([
          {"id", "Int32", nil, nil}, {"price", "BigDecimal", 10, 2}, {"weight", "BigDecimal", 8, nil}, {"ratio", "BigDecimal", nil, nil},
        ])

        content = CQL::SchemaDump.new(schema).generate_schema_content(:DecDumped, :dec_dumped)
        content.should contain("decimal :price, precision: 10, scale: 2\n")
        content.should contain("decimal :weight, null: true, precision: 8\n")
        content.should contain("decimal :ratio, null: true\n")
      end
    end

    it "reads and dumps a decimal on a live PostgreSQL, through create and alter" do
      require_postgres!
      schema = CQL::Schema.new(:decimal_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP TABLE IF EXISTS dec_live")
        schema.table :dec_live do
          primary :id, Int64
          decimal :price, precision: 10, scale: 2
          decimal :ratio, null: true
        end
        schema.dec_live.create!
        schema.alter(:dec_live) { add_column :tax, BigDecimal, precision: 6, scale: 3, null: false, default: "0" }

        read = schema.database.columns(:dec_live).to_h { |column| {column.name, {column.type, column.precision, column.scale}} }
        read.should eq({
          "id" => {"Int64", nil, nil}, "price" => {"BigDecimal", 10, 2}, "ratio" => {"BigDecimal", nil, nil}, "tax" => {"BigDecimal", 6, 3},
        })
        content = CQL::SchemaDump.new(schema).generate_schema_content(:DecLive, :dec_live)
        content.should contain("decimal :price, precision: 10, scale: 2\n")
        content.should contain("decimal :ratio, null: true\n")
        content.should contain("decimal :tax, default:")

        schema.alter(:dec_live) { remove_column :tax, BigDecimal, precision: 6, scale: 3, null: false, default: "0" }
        schema.database.column?(:dec_live, :tax).should be_false
      ensure
        schema.exec("DROP TABLE IF EXISTS dec_live")
        schema.close
      end
    end
  end

  describe "the schema mapping check" do
    it "takes a BigDecimal property for a decimal column, and refuses another type" do
      table = DecimalSqliteDB.tables[:dec_products]
      CQL::ActiveRecord::SchemaValidator.validate_model!("Product", DecimalSqliteDB, :dec_products,
        {"price" => "BigDecimal", "discount" => "BigDecimal | ::Nil"})
      expect_raises(CQL::ActiveRecord::SchemaMappingError, "type BigDecimal does not match model getter `price` type Float64") do
        CQL::ActiveRecord::SchemaValidator.validate_model!("Product", DecimalSqliteDB, :dec_products, {"price" => "Float64"})
      end
      table.columns[:name].model_type.should eq("String")
    end
  end

  describe "without cql/decimal" do
    it "does not compile a model with a BigDecimal property, and says what to require" do
      source = <<-CRYSTAL
        require "big"
        require "./src/cql"
        Shop = CQL::Schema.define(:shop, "sqlite3://%3Amemory%3A?initial_pool_size=0", CQL::Adapter::SQLite) do
          table :products do
            primary :id, Int64
            decimal :price, precision: 10, scale: 2
          end
        end
        class Product
          include CQL::ActiveRecord::Model(Int64)
          db_context schema: Shop, table: :products
          property price : BigDecimal
          def initialize(@price : BigDecimal)
          end
        end
        Product.new(BigDecimal.new("1")).attributes
        CRYSTAL
      success, _, error = Snippets.compile(source)
      success.should be_false
      error.should contain(%(Product#price is a BigDecimal: add `require "cql/decimal"`))
    end
  end
end
