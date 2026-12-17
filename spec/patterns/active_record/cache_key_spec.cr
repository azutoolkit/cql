require "./spec_helper"

CacheKeyDB = CQL::Schema.define(:cache_key_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("cache_key.db")) do
  table :cache_key_posts do
    primary :id, Int64
    text :title
    timestamps
  end

  table :cache_key_comments do
    primary :id, Int64
    bigint :cache_key_post_id
    text :body
    timestamps
  end

  table :cache_key_crates do
    primary :crate_no, Int64
    text :label
    timestamps
  end

  table :cache_key_tags do
    primary :id, Int64
    text :name
  end
end

class CacheKeyPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CacheKeyDB, table: :cache_key_posts

  property title : String = ""
  property created_at : Time?
  property updated_at : Time?

  has_many :comments, CacheKeyComment, foreign_key: :cache_key_post_id

  def initialize(@title = "")
  end
end

class CacheKeyComment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CacheKeyDB, table: :cache_key_comments

  property cache_key_post_id : Int64 = 0
  property body : String = ""
  property created_at : Time?
  property updated_at : Time?

  def initialize(@cache_key_post_id = 0_i64, @body = "")
  end
end

class CacheKeyCrate
  include CQL::ActiveRecord::Model(Int64)
  db_context CacheKeyDB, :cache_key_crates, primary_key: :crate_no

  property label : String = ""
  property created_at : Time?
  property updated_at : Time?

  def initialize(@label = "")
  end
end

class CacheKeyTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CacheKeyDB, table: :cache_key_tags

  property name : String = ""

  def initialize(@name = "")
  end
end

describe "cache_key and cache_version on relations" do
  before_each do
    CacheKeyDB.cache_key_posts.create!
    CacheKeyDB.cache_key_tags.create!
    CacheKeyDB.cache_key_comments.create!
    CacheKeyDB.cache_key_crates.create!
  end

  after_each do
    CacheKeyDB.cache_key_posts.drop!
    CacheKeyDB.cache_key_tags.drop!
    CacheKeyDB.cache_key_comments.drop!
    CacheKeyDB.cache_key_crates.drop!
  end

  it "names the query by its SQL and parameters" do
    a = CacheKeyPost.where(title: "a")
    a.cache_key.should match(/\Acache_key_db\/cache_key_posts\/query-[0-9a-f]{32}\z/)
    a.cache_key.should eq(a.annotate("feed").optimizer_hints("h").cache_key)
    a.cache_key.should eq(a.lock.cache_key) # SQLite refuses the lock itself; the key leaves it out
    a.cache_key.should_not eq(a.select(:id).cache_key)
    a.cache_key.should eq(CacheKeyPost.where(title: "a").cache_key)
    a.cache_key.should_not eq(CacheKeyPost.where(title: "b").cache_key)
    a.cache_key.should_not eq(a.order_by(id: :desc).cache_key)
  end

  it "versions the rows by count and latest updated_at, in one query" do
    CacheKeyPost.cache_version.should eq("0")
    first = CacheKeyPost.new("a").tap(&.save!)
    CacheKeyPost.new("b").save!
    statements = [] of String
    CQL::Telemetry.subscribe("cache-version") { |event| statements << event.sql }
    begin
      version = CacheKeyPost.cache_version
      latest = CacheKeyPost.order_by(updated_at: :desc).first!.updated_at.not_nil!
      version.should eq("2-#{latest.to_utc.to_s("%Y%m%d%H%M%S%6N")}")
    ensure
      CQL::Telemetry.unsubscribe("cache-version")
    end
    statements.size.should eq(2)
    statements.first.should eq(
      "SELECT COUNT(DISTINCT versioned_rows.id), MAX(versioned_rows.updated_at) FROM (SELECT cache_key_posts.id, cache_key_posts.updated_at " \
      "FROM cache_key_posts) AS versioned_rows")

    before = CacheKeyPost.where(title: "a").cache_key_with_version
    before.should start_with(CacheKeyPost.where(title: "a").cache_key + "-1-")
    first.touch(time: Time.utc + 1.second)
    CacheKeyPost.where(title: "a").cache_key_with_version.should_not eq(before)
    CacheKeyPost.where(title: "a").cache_key.should eq(CacheKeyPost.where(title: "a").cache_key)
  end

  it "counts a window, a DISTINCT and a lock correctly, and refuses a grouped relation" do
    3.times { |index| CacheKeyPost.new("t#{index}").save! }
    CacheKeyPost.new("t0").save! # a duplicate title: DISTINCT on the select list does not merge records
    CacheKeyPost.order_by(id: :asc).limit(2).cache_version.should start_with("2-")
    CacheKeyPost.limit(5).offset(2).cache_version.should start_with("2-")
    CacheKeyPost.where(title: "t0").lock.cache_version.should start_with("2-")
    CacheKeyPost.select(:title).distinct.cache_version.should start_with("4-")
    expect_raises(ArgumentError, "DISTINCT relation with limit") { CacheKeyPost.select(:title).distinct.limit(2).cache_version }
    CacheKeyPost.none.cache_version.should eq("0")
    CacheKeyPost.where(title: "t0").annotate("v").cache_version.should start_with("2-")
    first_two = CacheKeyPost.order_by(id: :asc).limit(2).to_a
    latest = first_two.max_of { |post| CacheKeyPost.find!(post.id!).updated_at.not_nil! }
    CacheKeyPost.order_by(id: :asc).limit(2).cache_version.should eq("2-#{latest.to_utc.to_s("%Y%m%d%H%M%S%6N")}")
    CacheKeyPost.from(CacheKeyPost.where(title: "t1")).cache_version.should start_with("1-")
    expect_raises(ArgumentError, "grouped relation") { CacheKeyPost.group(:title).cache_version }
  end

  it "counts each record of a join once, by the model's own updated_at" do
    post = CacheKeyPost.new("p").tap(&.save!)
    2.times { CacheKeyComment.new(post.id!, "c").save! }
    other = CacheKeyPost.new("q").tap(&.save!)
    CacheKeyComment.new(other.id!, "d").save!
    joined = CacheKeyPost.where(id: post.id!).joins(:comments)
    # Joined rows ordered by title: p, p, q. The window is the relation's, over joined rows; a repeated post counts once
    CacheKeyPost.joins(:comments).order_by(title: :asc).limit(2).cache_version.should start_with("1-")
    CacheKeyPost.joins(:comments).order_by(title: :asc).limit(3).cache_version.should start_with("2-")
    joined.cache_version.should eq("1-#{CacheKeyPost.find!(post.id!).updated_at.not_nil!.to_utc.to_s("%Y%m%d%H%M%S%6N")}")
  end

  it "counts by a primary key not named id" do
    3.times { |index| CacheKeyCrate.new("c#{index}").save! }
    CacheKeyCrate.cache_version.should match(/\A3-\d{20}\z/)
    CacheKeyCrate.order_by(label: :desc).limit(2).cache_version.should match(/\A2-\d{20}\z/)
  end

  it "versions by count alone without an updated_at column" do
    CacheKeyTag.new("x").save!
    CacheKeyTag.cache_version.should eq("1")
    CacheKeyTag.limit(1).cache_key_with_version.should end_with("-1")
  end
end
