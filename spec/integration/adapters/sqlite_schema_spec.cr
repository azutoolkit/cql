require "../spec_helper"

describe CQL::Schema do
  reset_data_schema = -> do
    Data.tables.delete(:clients)
    Data.table :customers do
      primary :id, Int32
      varchar :name
      varchar :email
      varchar :city
      integer :balance
      timestamps
    end

    Data.table :countries do
      primary :id, Int32
      varchar :country
    end
  end

  before_each do
    reset_data_schema.call
    Data.clients.drop! rescue nil
    Data.customers.drop! rescue nil
    Data.countries.drop! rescue nil
  end

  column_exists = ->(col : Symbol, table : Symbol) do
    begin
      query = "SELECT 1 FROM pragma_table_info('#{table}') WHERE name = '#{col}';\n"
      result = Data.exec_query do |conn|
        conn.query_one(query, as: Int32)
      end
      result
    rescue exception
      0
    end
  end

  index_exists = ->(index : Symbol, table : Symbol) do
    begin
      query = <<-SQL
      SELECT 1 FROM SQLite_master  WHERE type = 'index' AND tbl_name = '#{table}' AND name = '#{index}';
      SQL
      result = Data.exec_query do |conn|
        conn.query_one(query, as: Int32)
      end
      result
    rescue exception
      0
    end
  end

  it "creates a table" do
    Data.customers.create!

    table = Data.customers.table_name.to_s
    check_query = "SELECT name FROM sqlite_master WHERE type='table' AND name='#{table}'"
    name = Data.exec_query do |conn|
      conn.query_one(check_query, as: String)
    end

    name.should eq table
  end

  it "creates record in table" do
    Data.customers.create!

    customer = CustomerModel.new(nil, "John", "john@example.com", "New York", 100, Time.local, Time.local)

    Data.insert
      .into(:customers)
      .values(
        name: customer.name,
        email: customer.email,
        city: customer.city,
        balance: customer.balance
      ).commit

    total = Data.query.from(:customers).count(:id).first!(as: Int32)
    total.should eq 1
  end

  it "queries customers" do
    Data.customers.create!

    customer = CustomerModel.new(nil, "John", "john@example.com", "New York", 100)

    Data.insert
      .into(:customers)
      .values(
        name: customer.name,
        email: customer.email,
        city: customer.city,
        balance: customer.balance
      ).commit

    customers = Data.query.from(:customers).select.all!(CustomerModel)
    customers.size.should eq 1
  end

  it "creates a schema" do
    Data.tables.size.should eq(2)
    Data.tables[:customers].columns.size.should eq(7)
  end

  it "add a column to an existing table" do
    Data.customers.create!

    Data.alter :customers do
      add_column :country, String
    end

    column_exists.call(:country, :customers).should eq(1)
    Data.tables[:customers].columns.size.should eq(8)
  end

  it "drops a column from an existing table" do
    Data.customers.create!

    column_exists.call(:city, :customers).should eq(1)

    Data.alter :customers do
      remove_column :city
    end

    column_exists.call(:city, :customers).should eq(0)
    Data.tables[:customers].columns.has_key?(:city).should be_false
  end

  it "adds an index to a table" do
    Data.customers.create!

    Data.alter :customers do
      add_index :name, unique: true, name: "name_index"
    end

    index_exists.call(:name_index, :customers).should eq(1)
  end

  it "drops an index from a table" do
    Data.customers.create!

    Data.alter :customers do
      add_index :name, unique: true, name: "name_index"
    end

    index_exists.call(:name_index, :customers).should eq(1)

    Data.alter :customers do
      remove_index name: "name_index"
    end

    index_exists.call(:name_index, :customers).should eq(0)
  end

  it "renames a column in a table" do
    Data.customers.create!

    column_exists.call(:name, :customers).should eq(1)

    Data.alter :customers do
      rename_column :name, :full_name
    end

    column_exists.call(:name, :customers).should eq(0)
    column_exists.call(:full_name, :customers).should eq(1)
  end

  it "changes a column in a table" do
    Data.customers.create!

    column_exists.call(:name, :customers).should eq(1)

    expect_raises CQL::SQLiteUnsupportedFeatureError do
      Data.alter :customers do
        change_column :name, Int32
      end
    end
  end

  it "renames a table" do
    Data.customers.create!

    Data.alter :customers do
      rename_table :clients
    end

    Data.tables[:customers]?.should be_nil
    Data.tables[:clients]?.should_not be_nil

    Data.clients.drop!
  end

  it "throws exception adding foreign key to a table that doesn't exist" do
    Data.countries.create!

    expect_raises CQL::UnknownTableError, "declares no table :clients" do
      Data.alter :clients do
        foreign_key [:country_id], references: :countries, references_columns: [:id], name: :fk_country
      end
    end
  end

  it "raises when droping a foreign key from a table" do
    Data.customers.create!
    Data.countries.create!

    expect_raises CQL::SQLiteUnsupportedFeatureError do
      Data.alter :customers do
        remove_foreign_key :fk_country
      end
    end
  end
end
