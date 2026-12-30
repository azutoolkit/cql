require "../spec_helper"
require "./explicit_binding_spec"

private def no_params
  [] of DB::Any
end

describe "range conditions in hash-style where" do
  users = -> { Northwind.query.from(:users).select(:name) }

  it "keeps the end of an exclusive range out" do
    users.call.where(age: 18...65).to_sql
      .should eq({"SELECT users.name FROM users WHERE (users.age >= ?) AND (users.age < ?)", [18, 65] of DB::Any})
  end

  it "renders an inclusive range as BETWEEN" do
    users.call.where(age: 18..65).to_sql
      .should eq({"SELECT users.name FROM users WHERE users.age BETWEEN ? AND ?", [18, 65] of DB::Any})
  end

  it "renders one bound for an open range" do
    users.call.where(age: 18..).to_sql.should eq({"SELECT users.name FROM users WHERE users.age >= ?", [18] of DB::Any})
    users.call.where(age: ..65).to_sql.should eq({"SELECT users.name FROM users WHERE users.age <= ?", [65] of DB::Any})
    users.call.where(age: ...65).to_sql.should eq({"SELECT users.name FROM users WHERE users.age < ?", [65] of DB::Any})
  end

  it "applies to UPDATE and DELETE" do
    Northwind.update.table(:users).set(name: "x").where(age: 1...5).to_sql
      .should eq({"UPDATE users SET name = ? WHERE (users.age >= ?) AND (users.age < ?)", ["x", 1, 5] of DB::Any})
    Northwind.delete.from(:users).where(age: 1...5).to_sql
      .should eq({"DELETE FROM users WHERE (users.age >= ?) AND (users.age < ?)", [1, 5] of DB::Any})
  end
end

describe "column aliases in select" do
  it "renders select(column: :alias) as AS, after the plain columns" do
    Northwind.query.from(:users).select(name: :full_name).to_sql
      .should eq({"SELECT users.name AS full_name FROM users", no_params})
    Northwind.query.from(:users).select(:email, name: :full_name).to_sql
      .should eq({"SELECT users.email, users.name AS full_name FROM users", no_params})
  end

  it "quotes the alias with the identifiers" do
    quoting = Expression::Generator.new(CQL::Adapter::Postgres, true)
    Northwind.query.from(:users).select(name: :full_name).to_sql(quoting)[0]
      .should eq(%(SELECT "users"."name" AS "full_name" FROM "users"))
  end

  it "refuses an alias that is not an identifier" do
    expect_raises(Exception, "alias") { Northwind.query.from(:users).select(name: :"x, password") }
  end
end

describe "self-joins" do
  pair = -> { Northwind.query.from({:users => :a}, {:users => :b}) }

  it "keeps the alias a qualified name asks for" do
    pair.call.select("a.name", "b.name").where({"b.age" => 30}).order("b.name").to_sql
      .should eq({"SELECT a.name, b.name FROM users AS a, users AS b WHERE b.age = ? ORDER BY b.name ASC", [30] of DB::Any})
  end

  it "takes the alias from a Symbol key" do
    pair.call.select("a.id").where("b.age": 30).to_sql
      .should eq({"SELECT a.id FROM users AS a, users AS b WHERE b.age = ?", [30] of DB::Any})
  end

  it "orders and groups by the same column of both aliases" do
    pair.call.select("a.id").order("a.id", "b.id").to_sql[0]
      .should eq("SELECT a.id FROM users AS a, users AS b ORDER BY a.id ASC, b.id ASC")
    pair.call.select(a: [:age], b: [:age]).group("a.age", "b.age").to_sql[0]
      .should eq("SELECT a.age, b.age FROM users AS a, users AS b GROUP BY a.age, b.age")
  end

  it "keeps the alias in comparison helpers and aggregates" do
    pair.call.select("a.id").where_gt("b.age", 5).where_like("b.name", "A%").to_sql[0]
      .should eq("SELECT a.id FROM users AS a, users AS b WHERE (b.age > ?) AND (b.name LIKE ?)")
    pair.call.count(:"b.id").max(:"b.age").to_sql[0].should eq("SELECT COUNT(b.id), MAX(b.age) FROM users AS a, users AS b")
    pair.call.column_expression("b.id").alias_name.should eq("b")
  end

  it "keeps the alias of a merged query" do
    pair.call.select("a.id").merge(pair.call.select("b.name")).to_sql[0]
      .should eq("SELECT a.id, b.name FROM users AS a, users AS b")
  end

  it "does not reuse an aliased column of another table after from changes" do
    query = pair.call.select("b.name")
    query.from({:users => :a}, {:customers => :b}).select("b.name").to_sql[0]
      .should eq("SELECT b.name FROM users AS a, customers AS b")
    query.columns.last.table.not_nil!.table_name.should eq(:customers)
  end

  it "survives a clone" do
    pair.call.select("b.name").clone.to_sql[0].should eq("SELECT b.name FROM users AS a, users AS b")
  end
end

describe "statements without content" do
  it "inserts a row of defaults when no column is named" do
    row = {} of Symbol => DB::Any
    Northwind.insert.into(:users).values(row).to_sql.should eq({"INSERT INTO users DEFAULT VALUES", no_params})
    Northwind.insert.into(:users).values(row).to_sql(Expression::Generator.new(CQL::Adapter::Postgres))[0]
      .should eq("INSERT INTO users DEFAULT VALUES")
    Northwind.insert.into(:users).values(row).to_sql(Expression::Generator.new(CQL::Adapter::MySql))[0]
      .should eq("INSERT INTO users () VALUES ()")
  end

  it "refuses an INSERT without a row, and several rows without columns" do
    expect_raises(ArgumentError, "values or a query") { Northwind.insert.into(:users).to_sql }
    expect_raises(ArgumentError, "values or a query") { Northwind.insert.into(:users).values([] of Hash(Symbol, DB::Any)).to_sql }
    row = {} of Symbol => DB::Any
    expect_raises(ArgumentError, "one row") { Northwind.insert.into(:users).values(row).values(row).to_sql }
  end

  it "keeps the columns of the first row after an empty one is refused" do
    insert = Northwind.insert.into(:users).values({} of Symbol => DB::Any)
    expect_raises(ArgumentError) { insert.values(name: "Ada") }
  end

  it "refuses ON CONFLICT on an insert without columns" do
    expect_raises(ArgumentError, "at least one inserted column") do
      Northwind.insert.into(:users).values.on_conflict(:id).do_nothing.to_sql
    end
  end

  it "refuses an UPDATE that sets nothing" do
    expect_raises(ArgumentError, "at least one column") { Northwind.update.table(:users).where(id: 1).to_sql }
  end

  it "sets a column once, to the last value given" do
    Northwind.update.table(:users).set(name: "a", age: 1).set(name: "b").where(id: 1).to_sql
      .should eq({"UPDATE users SET name = ?, age = ? WHERE users.id = ?", ["b", 1, 1] of DB::Any})
  end

  it "refuses a where without conditions" do
    none = {} of Symbol => DB::Any
    expect_raises(ArgumentError, "at least one condition") { Northwind.query.from(:users).where(none) }
    expect_raises(ArgumentError, "at least one condition") { Northwind.update.table(:users).set(name: "a").where(none) }
    expect_raises(ArgumentError, "at least one condition") { Northwind.delete.from(:users).where(none) }
  end
end

describe "CQL::Query#unscope" do
  it "removes aggregates and aliased columns with :select" do
    Northwind.query.from(:users).select(:name, count: :id).select(email: :mail).unscope(:select).to_sql
      .should eq(Northwind.query.from(:users).to_sql)
  end

  it "removes the row lock" do
    postgres = -> { Expression::Generator.new(CQL::Adapter::Postgres) }
    locked = Northwind.query.from(:users).select(:name).lock
    locked.unscope(:lock).to_sql(postgres.call)[0].should eq("SELECT users.name FROM users")
  end

  it "refuses a scope it does not know" do
    expect_raises(ArgumentError, "Unknown scope :wher") { Northwind.query.from(:users).unscope(:wher) }
  end
end

describe CQL::Paging do
  it "gives the offset of a 1-based page" do
    CQL::Paging.offset(1, 10).should eq(0)
    CQL::Paging.offset(3, 25).should eq(50)
  end

  it "gives a page past the largest OFFSET that offset, not an OverflowError" do
    CQL::Paging.offset(Int32::MAX, 1).should eq(Int32::MAX - 1)
    CQL::Paging.offset(Int32::MAX, 10).should eq(Int32::MAX)
    CQL::Paging.offset(Int32::MAX, Int32::MAX).should eq(Int32::MAX)
  end

  it "refuses a page or a page size below 1" do
    expect_raises(ArgumentError, "page must be 1 or greater") { CQL::Paging.offset(0, 10) }
    expect_raises(ArgumentError, "per_page must be 1 or greater") { CQL::Paging.offset(1, 0) }
    expect_raises(ArgumentError, "page must be 1 or greater") { TestUser.page(0, 10) }
    expect_raises(ArgumentError, "page must be 1 or greater") { CQL::Repository(TestUser, Int32).new(UserDB, :users).page(-1) }
    expect_raises(ArgumentError, "per_page must be 1 or greater") { TestUser.per_page(-1) }
    expect_raises(ArgumentError, "per_page must be 1 or greater") { CQL::Repository(TestUser, Int32).new(UserDB, :users).per_page(0) }
    expect_raises(ArgumentError, "limit must be 1 or greater") { TestUser.after_cursor(1, limit: -1) }
    expect_raises(ArgumentError, "limit must be 1 or greater") { TestUser.before_cursor(1, limit: 0) }
    expect_raises(ArgumentError, "limit must be 1 or greater") { TestUser.paginate_by(:id, 1, limit: -1) }
  end
end

describe "statements on a bound schema" do
  it "renders INSERT ... SELECT and subqueries in UPDATE and DELETE with the binding" do
    ExplicitBindingSpec.with_databases do |_, _, first_binding, second_binding|
      bound = ExplicitBindingSpec::Mapping.bind(first_binding)
      ExplicitBindingSpec::BoundUser.on(first_binding).create!(name: "copied")
      names = bound.query.from(:bound_users).select(:name)
      bound.insert.into(:bound_soft_users).query(names).commit
      bound.query.from(:bound_soft_users).select(:name).all(as: String).should eq(["copied"])

      ids = bound.query.from(:bound_users).select(:id)
      key = ExplicitBindingSpec::Mapping.bound_users.columns[:id].expression
      bound.update.table(:bound_users).set(name: "renamed").where { key.in(ids) }.commit.rows_affected.should eq(1)
      bound.delete.from(:bound_users).where { key.in(ids) }.commit.rows_affected.should eq(1)

      foreign = ExplicitBindingSpec::Mapping.bind(second_binding).query.from(:bound_users).select(:id)
      expect_raises(CQL::Error, "different bindings") { bound.delete.from(:bound_users).where { key.in(foreign) }.to_sql }
    end
  end
end
