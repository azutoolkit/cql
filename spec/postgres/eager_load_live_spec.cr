require "../spec_helper"
require "../support/native_database"

# eager_load against a real PostgreSQL (DATABASE_URL), on both drivers: the pg shard and CQL's native engine.
# Pending without a server.

EagerLiveDB = CQL::Schema.define(
  :eager_live,
  adapter: postgres_available? ? CQL::Adapter::Postgres : CQL::Adapter::SQLite,
  uri: postgres_available? ? postgres_database_url : spec_sqlite_uri("eager_live_fallback.db")
) do
  table :eager_live_authors do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :eager_live_posts do
    primary :id, Int64, auto_increment: true
    bigint :eager_live_author_id
    text :title
    timestamp :published_at
    boolean :featured, default: false
  end
end

class EagerLivePost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLiveDB, table: :eager_live_posts

  property eager_live_author_id : Int64 = 0
  property title : String = ""
  property published_at : Time = Time.utc(2026, 1, 1)
  property featured : Bool = false
  belongs_to :author, EagerLiveAuthor, :eager_live_author_id

  def initialize(@eager_live_author_id = 0_i64, @title = "", @published_at = Time.utc(2026, 1, 1), @featured = false)
  end
end

class EagerLiveAuthor
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLiveDB, table: :eager_live_authors

  property name : String = ""
  has_many :posts, EagerLivePost, foreign_key: :eager_live_author_id

  def initialize(@name = "")
  end
end

private def eager_live_check(authors : Array(EagerLiveAuthor)) : Nil
  authors.map(&.name).should eq(["ada", "bob"])
  ada = authors.first
  ada.posts.map(&.title).sort!.should eq(["a1", "a2"])
  a1 = ada.posts.to_a.find! { |post| post.title == "a1" }
  {a1.published_at, a1.featured}.should eq({Time.utc(2026, 3, 4, 5, 6, 7), true})
  authors.last.posts.to_a.should be_empty
end

describe "eager_load on a live PostgreSQL" do
  it "reads the records and their associations from one joined query, on both drivers" do
    require_postgres!
    EagerLiveDB.exec("DROP TABLE IF EXISTS eager_live_posts")
    EagerLiveDB.exec("DROP TABLE IF EXISTS eager_live_authors")
    EagerLiveDB.eager_live_authors.create!
    EagerLiveDB.eager_live_posts.create!
    begin
      ada = EagerLiveAuthor.new("ada").tap(&.save!)
      EagerLiveAuthor.new("bob").save!
      EagerLivePost.new(ada.id!, "a1", Time.utc(2026, 3, 4, 5, 6, 7), true).save!
      EagerLivePost.new(ada.id!, "a2").save!

      authors = [] of EagerLiveAuthor
      count_queries { authors = EagerLiveAuthor.eager_load(:posts).order_by(name: :asc).all }.size.should eq(1)
      eager_live_check(authors)
      EagerLiveAuthor.eager_load(:posts).order_by(name: :asc).limit(1).all.first.posts.size.should eq(2)
      EagerLivePost.eager_load(:author).where { author.name == "ada" }.all.map { |post| post.author.try(&.name) }
        .should eq(["ada", "ada"])

      open_native(postgres_database_url) do |native|
        eager_live_check(EagerLiveAuthor.on(native).eager_load(:posts).order_by(name: :asc).all)
        EagerLiveAuthor.on(native).eager_load(:posts).order_by(name: :desc).offset(1).all.map(&.name).should eq(["ada"])
      end
    ensure
      EagerLiveDB.exec("DROP TABLE IF EXISTS eager_live_posts")
      EagerLiveDB.exec("DROP TABLE IF EXISTS eager_live_authors")
    end
  end
end
