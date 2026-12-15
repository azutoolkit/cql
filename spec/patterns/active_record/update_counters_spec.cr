require "./spec_helper"

CounterDB = CQL::Schema.define(:counter_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("update_counters.db")) do
  table :counter_posts do
    primary :id, Int64
    text :title
    integer :views, default: 0
    integer :likes, null: true
  end

  table :counter_versioned do
    primary :id, Int64
    integer :views, default: 0
    lock_version :version
  end
end

class CounterVersioned
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::OptimisticLocking
  db_context schema: CounterDB, table: :counter_versioned

  property views : Int32 = 0
  property version : Int32 = 1

  optimistic_locking version_column: :version

  def initialize(@views = 0)
  end
end

class CounterPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CounterDB, table: :counter_posts

  property title : String = ""
  property views : Int32 = 0
  property likes : Int32? = nil

  def initialize(@title = "", @views = 0, @likes = nil)
  end
end

private def counts : Array({String, Int32, Int32?})
  CounterPost.order_by(title: :asc).map { |post| {post.title, post.views, post.likes} }
end

describe "update_counters" do
  before_each do
    CounterDB.counter_posts.create!
    [{"a", 5, nil}, {"b", 0, 2}, {"c", 1, 1}].each { |title, views, likes| CounterPost.new(title, views, likes).save! }
  end

  after_each { CounterDB.counter_posts.drop! }

  it "adds in the database, treating NULL as 0, on the relation's rows" do
    CounterPost.where(title: ["a", "b"]).update_counters(views: 2, likes: 1).should eq(2)
    counts.should eq([{"a", 7, 1}, {"b", 2, 3}, {"c", 1, 1}])
    CounterPost.query.update_counters(views: -1).should eq(3)
    counts.map { |row| row[1] }.should eq([6, 1, 0])
  end

  it "takes one key or several on the model class, and increments or decrements one column" do
    a, b, c = CounterPost.order_by(title: :asc).to_a.map(&.id!)
    CounterPost.update_counters(a, views: 10).should eq(1)
    CounterPost.update_counters([b, c], likes: 5).should eq(2)
    CounterPost.increment_counter(:views, c).should eq(1)
    CounterPost.increment_counter(:views, [a, b], by: 3).should eq(2)
    CounterPost.decrement_counter(:likes, b, by: 2).should eq(1)
    counts.should eq([{"a", 18, nil}, {"b", 3, 5}, {"c", 2, 6}])
  end

  it "renders COALESCE(column, 0) + ? with the amounts bound, on every dialect" do
    statement = CounterDB.update.table(:counter_posts).set(title: "x").increment(views: 1, likes: -2).where(id: 7)
    statement.to_sql.should eq({
      "UPDATE counter_posts SET title = ?, views = COALESCE(views, 0) + ?, likes = COALESCE(likes, 0) + ? WHERE counter_posts.id = ?",
      ["x", 1_i64, -2_i64, 7] of DB::Any,
    })
    statement.to_sql(Expression::Generator.new(CQL::Adapter::Postgres))[0].should eq(
      "UPDATE counter_posts SET title = $1, views = COALESCE(views, 0) + $2, likes = COALESCE(likes, 0) + $3 WHERE counter_posts.id = $4")
    statement.to_sql(Expression::Generator.new(CQL::Adapter::MySql))[0].should contain("views = COALESCE(views, 0) + ?")
  end

  it "refuses a readonly relation, an unknown column and the primary key, and changes nothing for none" do
    expect_raises(CQL::ReadOnlyRecord) { CounterPost.query.readonly.update_counters(views: 1) }
    expect_raises(CQL::UnknownColumnError) { CounterPost.query.update_counters({:nope => 1_i64}) } # keywords are checked when compiled
    expect_raises(ArgumentError, "primary key") { CounterPost.query.update_counters(id: 1) }
    CounterPost.none.update_counters(views: 1).should eq(0)
    counts.map { |row| row[1] }.should eq([5, 0, 1])
  end

  it "refuses a column that is not a number" do
    expect_raises(ArgumentError, "update_counters needs a numeric column: CounterPost.title is String") do
      CounterPost.query.update_counters(title: 1)
    end
    expect_raises(ArgumentError, "update_counters cannot change the primary key") { CounterPost.query.update_counters(id: 1) }
  end

  it "raises the version, so a stale loaded record cannot be saved over the counts" do
    CounterDB.counter_versioned.create!
    begin
      record = CounterVersioned.new(3)
      record.save!
      CounterVersioned.update_counters(record.id!, views: 2).should eq(1)
      CounterVersioned.find!(record.id!).try { |fresh| {fresh.views, fresh.version} }.should eq({5, 2})
      record.views = 10
      expect_raises(CQL::OptimisticLockError) { record.update! }
    ensure
      CounterDB.counter_versioned.drop!
    end
  end

  it "keeps the last amount for a column given twice on CQL::Update" do
    statement = CounterDB.update.table(:counter_posts).increment(views: 1).set(views: 9).increment(views: 2)
    statement.to_sql[0].should eq("UPDATE counter_posts SET views = COALESCE(views, 0) + ?")
    statement.to_sql[1].should eq([2_i64] of DB::Any)
  end

  it "keeps loaded records as they were until reloaded" do
    post = CounterPost.find_by!(title: "a")
    CounterPost.increment_counter(:views, post.id!)
    post.views.should eq(5)
    post.reload!.views.should eq(6)
  end
end
