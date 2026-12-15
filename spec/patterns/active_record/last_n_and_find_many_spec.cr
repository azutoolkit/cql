require "./spec_helper"

ManyFindDB = CQL::Schema.define(:many_find_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("many_find.db")) do
  table :many_find_posts do
    primary :id, Int64
    text :title
    integer :rank
  end

  table :many_find_badges do
    primary :id, UUID
    text :name
  end
end

class ManyFindBadge
  include CQL::ActiveRecord::Model(UUID)
  db_context schema: ManyFindDB, table: :many_find_badges

  property name : String = ""

  def initialize(@name = "")
  end
end

class ManyFindPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ManyFindDB, table: :many_find_posts

  property title : String = ""
  property rank : Int32 = 0

  def initialize(@title = "", @rank = 0)
  end
end

describe "last(n) and find with several keys" do
  before_each do
    ManyFindDB.many_find_posts.create!
    ManyFindDB.many_find_badges.create!
    [{"a", 3}, {"b", 1}, {"c", 2}, {"d", 1}].each { |title, rank| ManyFindPost.new(title, rank).save! }
  end

  after_each do
    ManyFindDB.many_find_posts.drop!
    ManyFindDB.many_find_badges.drop!
  end

  it "reads the last n records in the relation's order, with one LIMIT n query" do
    sqls = [] of String
    CQL::Telemetry.subscribe("last-n") { |event| sqls << event.sql }
    begin
      ManyFindPost.last(2).map(&.title).should eq(%w[c d])
      ManyFindPost.order_by(rank: :asc).last(3).map(&.title).should eq(%w[d c a]) # ties broken by id
    ensure
      CQL::Telemetry.unsubscribe("last-n")
    end
    sqls.size.should eq(2)
    sqls.last.should end_with("ORDER BY many_find_posts.rank DESC, many_find_posts.id DESC LIMIT ?")
    ManyFindPost.last(0).should be_empty
    ManyFindPost.last(10).map(&.title).should eq(%w[a b c d])
    expect_raises(ArgumentError, "non-negative") { ManyFindPost.last(-1) }
  end

  it "keeps the last n of a window, of loaded records and of a column select" do
    ManyFindPost.order_by(id: :asc).limit(3).last(2).map(&.title).should eq(%w[b c])
    loaded = ManyFindPost.order_by(id: :asc).load
    loaded.last(1).map(&.title).should eq(%w[d])
    ManyFindPost.order_by(id: :asc).select(:title).last(2).map(&.title).should eq(%w[c d])
  end

  it "finds several records by key, in the order given, each once" do
    ids = ManyFindPost.order_by(id: :asc).pluck(:id, as: Int64)
    ManyFindPost.find([ids[2], ids[0]]).map(&.title).should eq(%w[c a])
    ManyFindPost.find(ids[3], ids[1], ids[3]).map(&.title).should eq(%w[d b])
    ManyFindPost.where(rank: 1).find([ids[0], ids[1]]).map(&.title).should eq(%w[b])
    ManyFindPost.find([] of Int64).should be_empty
    ManyFindPost.find([ids[0], 999_i64]).map(&.title).should eq(%w[a])
    ManyFindPost.find!(ids[0], ids[1]).size.should eq(2)
    expect_raises(DB::NoResultsError, "in 999") { ManyFindPost.find!([ids[0], 999_i64]) }
    ManyFindPost.find(ids[0]).not_nil!.title.should eq("a")                           # one key keeps returning one record
    ManyFindPost.find([ids[1].to_i32, ids[0].to_i32]).map(&.title).should eq(%w[b a]) # Int32 keys for Int64 ids
    expect_raises(ArgumentError, "column select") { ManyFindPost.select(:title).find([ids[0]]) }
  end

  it "reads integer text as a key and skips keys the key type cannot hold" do
    ids = ManyFindPost.order_by(id: :asc).pluck(:id, as: Int64)
    ManyFindPost.find([ids[1].to_s, ids[0].to_s]).map(&.title).should eq(%w[b a])
    ManyFindPost.find([ids[0], UInt64::MAX, "nope"]).map(&.title).should eq(%w[a])
    expect_raises(DB::NoResultsError, "in #{UInt64::MAX}, nope") { ManyFindPost.find!([ids[0], UInt64::MAX, "nope", "nope"]) }
    ManyFindPost.lock.find([] of Int64).should be_empty # no statement is rendered for no keys
  end

  it "matches UUID keys by value, whatever their spelling" do
    badges = %w[x y].map { |name| ManyFindBadge.new(name).tap(&.save!) }
    first, second = badges.map(&.id.not_nil!)
    ManyFindBadge.find([second.to_s.upcase, first]).map(&.name).should eq(%w[y x])
    ManyFindBadge.find!(first.to_s, second).size.should eq(2)
    expect_raises(DB::NoResultsError, "not-a-uuid") { ManyFindBadge.find!([first.to_s, "not-a-uuid"]) }
  end

  it "reads keys in chunks the parameter limit allows" do
    ids = ManyFindPost.order_by(id: :asc).pluck(:id, as: Int64)
    many = ids.reverse + (1_i64..40_000_i64).to_a
    ManyFindPost.find(many).map(&.title).should eq(%w[d c b a])
  end

  it "applies a relation's limit and offset to all the keys at once" do
    ids = ManyFindPost.order_by(id: :asc).pluck(:id, as: Int64)
    ManyFindPost.order_by(id: :asc).limit(2).find(ids.reverse).map(&.title).should eq(%w[b a])
    ManyFindPost.order_by(id: :asc).offset(1).limit(2).find(ids).map(&.title).should eq(%w[b c])
    spread = [ids[0]] + (100_000_i64..140_000_i64).to_a + ids[1..]
    expect_raises(ArgumentError, "after limit or offset takes at most") { ManyFindPost.limit(2).find(spread) }
  end

  it "keeps a relation's state through last(n): none, readonly and preloads" do
    ManyFindPost.none.last(2).should be_empty
    ManyFindPost.readonly.last(1).first.readonly?.should be_true
    ManyFindPost.first(2).map(&.title).should eq(%w[a b])
  end
end
