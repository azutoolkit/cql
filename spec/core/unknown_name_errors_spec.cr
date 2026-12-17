require "../spec_helper"

private UNKNOWN_DB = CQL::Schema.define(:unknown_names, "sqlite3://%3Amemory%3A?initial_pool_size=0", CQL::Adapter::SQLite) do
  table :posts do
    primary :id, Int64
    text :title
    text :body
  end

  table :users do
    primary :id, Int64
    text :email
  end
end

struct UnknownNamesGhost
  include CQL::ActiveRecord::Model(Int64)
  db_context UNKNOWN_DB, :postz

  property id : Int64?
  property title : String

  def initialize(@title : String)
  end
end

struct UnknownNamesUser
  include CQL::ActiveRecord::Model(Int64)
  db_context UNKNOWN_DB, :users

  property id : Int64?
  property email : String

  scope :misspelled, -> { where({:emial => "a"}) } # the Hash form: keywords are checked when compiled

  def initialize(@email : String)
  end
end

private def table_error(&) : CQL::UnknownTableError
  expect_raises(CQL::UnknownTableError) { yield }
end

private def column_error(&) : CQL::UnknownColumnError
  expect_raises(CQL::UnknownColumnError) { yield }
end

private TABLE_MESSAGE = "Schema :unknown_names declares no table :postz. Did you mean :posts? It declares: posts, users. " \
                        "Declare it with `table :postz` in the schema, or run the code that declares it (a migration's create_table) before this."

private COLUMN_MESSAGE = "Table :users declares no column :emial. Did you mean :email? It declares: email, id. " \
                         "Declare it in the table block of the schema, or add it with add_column in a migration."

describe "Errors for a table or column that is not declared" do
  it "names the schema, the closest table, the declared tables and the fix" do
    error = table_error { UNKNOWN_DB.fetch_table(:postz) }
    error.message.should eq(TABLE_MESSAGE)
    {error.table, error.schema, error.declared}.should eq({"postz", "unknown_names", %w[posts users]})
    error.should be_a(CQL::Schema::Error)
  end

  it "raises the same error wherever a table is looked up" do
    table_error { UNKNOWN_DB.postz }.message.should eq(TABLE_MESSAGE)
    table_error { UNKNOWN_DB.fetch_table("postz") }.message.should eq(TABLE_MESSAGE)
    table_error { UNKNOWN_DB.alter(:postz) { } }.message.should eq(TABLE_MESSAGE)
    table_error { UNKNOWN_DB.insert.into(:postz) }.message.should eq(TABLE_MESSAGE)
    table_error { UNKNOWN_DB.update.table(:postz) }.message.should eq(TABLE_MESSAGE)
    table_error { UNKNOWN_DB.delete.from(:postz) }.message.should eq(TABLE_MESSAGE)
    table_error { UNKNOWN_DB.query.from(:postz) }.message.should eq(TABLE_MESSAGE)
  end

  it "finds a declared table by symbol or string, and leaves the tables hash as it was" do
    UNKNOWN_DB.fetch_table(:posts).should be(UNKNOWN_DB.tables[:posts])
    UNKNOWN_DB.fetch_table("users").should be(UNKNOWN_DB.users)
    expect_raises(KeyError) { UNKNOWN_DB.tables[:postz] }
    UNKNOWN_DB.tables[:postz]?.should be_nil
  end

  it "suggests nothing when no name is close, and cuts a long list" do
    table_error { UNKNOWN_DB.fetch_table(:invoices) }.message.to_s
      .should start_with("Schema :unknown_names declares no table :invoices. It declares: posts, users. ")

    names = (1..15).map { |number| "table_%02d" % number }
    CQL::UnknownTableError.new("orders", "big", names.reverse).message.to_s
      .should contain("It declares: #{names.first(12).join(", ")} and 3 more.")
    CQL::UnknownTableError.new("orders", "empty", [] of String).message.to_s.should contain("It declares no tables.")
  end

  it "names the model bound to an undeclared table" do
    message = "UnknownNamesGhost is bound to table :postz (db_context), which schema :unknown_names does not declare. " \
              "Did you mean :posts? It declares: posts, users. Declare the table in the schema, or correct the name in db_context."
    table_error { UnknownNamesGhost.new("a").save! }.message.should eq(message)
    table_error { UnknownNamesGhost.create!(title: "a") }.message.should eq(message)
    table_error { UnknownNamesGhost.table_columns }.message.should eq(message)
    table_error { UnknownNamesGhost.update!(1_i64, {:title => "b".as(DB::Any)}) }.message.should eq(message)
  end

  it "names the table, the closest column, the declared columns and the fix" do
    error = column_error { UNKNOWN_DB.users.fetch_column(:emial) }
    error.message.should eq(COLUMN_MESSAGE)
    {error.column, error.table, error.declared}.should eq({"emial", "users", %w[email id]})
    error.should be_a(CQL::Error)
  end

  it "raises the same error wherever a column is looked up" do
    column_error { UNKNOWN_DB.users.emial }.message.should eq(COLUMN_MESSAGE)
    column_error { UNKNOWN_DB.insert.into(:users).values(emial: "a") }.message.should eq(COLUMN_MESSAGE)
    column_error { UNKNOWN_DB.update.table(:users).set(emial: "a") }.message.should eq(COLUMN_MESSAGE)
    column_error { UNKNOWN_DB.delete.from(:users).where(emial: "a") }.message.should eq(COLUMN_MESSAGE)
    column_error { UNKNOWN_DB.query.from(:users).where(emial: "a").to_sql }.message.should eq(COLUMN_MESSAGE)
    column_error { UNKNOWN_DB.query.from(:users).where("users.emial": "a").to_sql }.message.should eq(COLUMN_MESSAGE)
    UNKNOWN_DB.users.fetch_column(:email).should be(UNKNOWN_DB.users.columns[:email])
  end

  it "lists the columns of every table of a join" do
    joined = UNKNOWN_DB.query.from(:users).join(:posts) { |j| j.posts.id.eq(j.users.id) }
    error = column_error { joined.where(titel: "a").to_sql }
    error.message.to_s.should start_with("The query's tables (users, posts) declare no column :titel. " \
                                         "Did you mean :title? It declares: body, email, id, title.")
    error.declared.should eq(%w[body email id title])
  end

  it "suggests a name one edit away for a short name, and two for a longer one" do
    suggest = ->(name : String, declared : Array(String)) { CQL::UnknownName.suggestion(name, declared) }
    suggest.call("tags", %w[logs]).should eq("")
    suggest.call("tag", %w[tags]).should eq(" Did you mean :tags?")
    suggest.call("emial", %w[email]).should eq(" Did you mean :email?")
    suggest.call("email", %w[body]).should eq("")
  end

  it "cuts a very long name in the message and suggests nothing for it" do
    hostile = "x" * 200_000
    declared = (1..500).map { |number| "x" * 60 + number.to_s }
    elapsed = Time.measure do
      error = CQL::UnknownColumnError.new(hostile, "users", declared)
      error.message.to_s.size.should be < 1_500
      error.message.to_s.should contain("declares no column :#{"x" * 64}…. It declares:")
      error.column.should eq(hostile)
    end
    elapsed.should be < 30.seconds # the distance to 500 names of this size would take minutes
    table_error { UNKNOWN_DB.fetch_table(hostile) }.message.to_s.size.should be < 600
  end

  it "passes through a scope, so the scope's author reads which name is wrong" do
    column_error { UnknownNamesUser.misspelled.to_sql }.message.should eq(COLUMN_MESSAGE)
  end

  it "names the model for insert_all and touch_all too" do
    table_error { UnknownNamesGhost.insert_all([{title: "a"}]) }.message.to_s.should start_with("UnknownNamesGhost is bound")
    column_error { UnknownNamesUser.touch_all([1_i64], :emial) }.message.should eq(COLUMN_MESSAGE)
  end

  it "names what a filter block may read when it names a table the query does not" do
    expect_raises(ArgumentError, "The query has no table or alias :user. Did you mean :users? It reads from: users.") do
      UNKNOWN_DB.query.from(:users).where { user.email == "a" }.to_sql
    end
  end
end
