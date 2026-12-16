require "./spec_helper"

NestedPreloadDB = CQL::Schema.define(:nested_preload_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("nested_preload.db")) do
  table :np_authors do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :np_profiles do
    primary :id, Int64, auto_increment: true
    bigint :np_author_id
    text :country
  end

  table :np_posts do
    primary :id, Int64, auto_increment: true
    bigint :np_author_id
    text :title
  end

  table :np_comments do
    primary :id, Int64, auto_increment: true
    bigint :np_post_id
    text :body
  end

  table :np_votes do
    primary :id, Int64, auto_increment: true
    bigint :np_comment_id
    references :target, polymorphic: true, null: true
  end

  table :np_tags do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :np_taggings do
    primary :id, Int64, auto_increment: true
    bigint :np_post_id
    bigint :np_tag_id
  end

  table :np_badges do
    primary :id, Int64, auto_increment: true
    bigint :np_author_id
    text :label
  end
end

class NpVote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedPreloadDB, table: :np_votes

  property np_comment_id : Int64 = 0
  property target_id : Int64? = nil
  property target_type : String? = nil
  belongs_to :comment, NpComment, :np_comment_id
  belongs_to :raw_comment, NpComment, :np_comment_id, cache: false
  belongs_to :target, polymorphic: [NpPost]

  def initialize(@np_comment_id = 0_i64)
  end
end

class NpTagging
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedPreloadDB, table: :np_taggings

  property np_post_id : Int64 = 0
  property np_tag_id : Int64 = 0

  def initialize(@np_post_id = 0_i64, @np_tag_id = 0_i64)
  end
end

class NpTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedPreloadDB, table: :np_tags

  property name : String = ""
  has_many :taggings, NpTagging, foreign_key: :np_tag_id

  def initialize(@name = "")
  end
end

class NpComment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedPreloadDB, table: :np_comments

  property np_post_id : Int64 = 0
  property body : String = ""
  belongs_to :post, NpPost, :np_post_id
  has_many :votes, NpVote, foreign_key: :np_comment_id
  has_one :author, NpAuthor, through: :post

  def initialize(@np_post_id = 0_i64, @body = "")
  end
end

class NpPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedPreloadDB, table: :np_posts

  property np_author_id : Int64 = 0
  property title : String = ""
  belongs_to :author, NpAuthor, :np_author_id
  has_many :comments, NpComment, foreign_key: :np_post_id
  many_to_many :tags, NpTag, join_through: NpTagging, foreign_key: :np_post_id, association_foreign_key: :np_tag_id

  def initialize(@np_author_id = 0_i64, @title = "")
  end
end

class NpProfile
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedPreloadDB, table: :np_profiles

  property np_author_id : Int64 = 0
  property country : String = ""
  belongs_to :author, NpAuthor, :np_author_id, optional: false

  def initialize(@np_author_id = 0_i64, @country = "")
  end
end

struct NpBadge
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedPreloadDB, table: :np_badges

  property np_author_id : Int64 = 0
  property label : String = ""
  belongs_to :author, NpAuthor, :np_author_id

  def initialize(@np_author_id = 0_i64, @label = "")
  end
end

class NpAuthor
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedPreloadDB, table: :np_authors

  property name : String = ""
  has_many :posts, NpPost, foreign_key: :np_author_id
  has_one :profile, NpProfile, foreign_key: :np_author_id
  has_many :badges, NpBadge, foreign_key: :np_author_id
  has_many :comments, NpComment, through: :posts

  def initialize(@name = "")
  end
end

# Records which records `cql_preload` is handed, to show a record shared by several parents is preloaded once.
class NpProbe
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedPreloadDB, table: :np_authors

  property name : String = ""
  class_property handed = [] of Array(String)

  # Replaces the generated `cql_preload` on purpose: this model only records its arguments.
  def self.cql_preload(records : Array(self), paths : Array(Array(Symbol))) : Nil
    handed << records.map(&.name)
  end

  def initialize(@name = "")
  end
end

NESTED_PRELOAD_TABLES = %w[np_authors np_profiles np_posts np_comments np_votes np_tags np_taggings np_badges]

# ada: posts a1 (comments "a1-x" with one vote, "a1-y") and a2 (no comments), a UK profile; bob: post b1 (comment "b1-x").
private def seed_nested_preload : Nil
  ada = NpAuthor.new("ada").tap(&.save!)
  bob = NpAuthor.new("bob").tap(&.save!)
  NpProfile.new(ada.id!, "UK").save!
  a1 = NpPost.new(ada.id!, "a1").tap(&.save!)
  NpPost.new(ada.id!, "a2").save!
  b1 = NpPost.new(bob.id!, "b1").tap(&.save!)
  NpVote.new(NpComment.new(a1.id!, "a1-x").tap(&.save!).id!).save!
  NpComment.new(a1.id!, "a1-y").save!
  NpComment.new(b1.id!, "b1-x").save!
  NpBadge.new(ada.id!, "first").save!
end

private def authors(relation) : Array(NpAuthor)
  relation.order_by(name: :asc).all
end

private def bodies(author : NpAuthor) : Array(Array(String))
  author.posts.to_a.sort_by(&.title).map(&.comments.to_a.map(&.body).sort!)
end

describe "nested preload" do
  before_each do
    {% for table in NESTED_PRELOAD_TABLES %}
      NestedPreloadDB.{{ table.id }}.create!
    {% end %}
    seed_nested_preload
  end

  after_each do
    {% for table in NESTED_PRELOAD_TABLES %}
      NestedPreloadDB.{{ table.id }}.drop!
    {% end %}
  end

  it "loads has_many then has_many with one query per level" do
    loaded = [] of NpAuthor
    count_queries { loaded = authors(NpAuthor.preload(posts: :comments)) }.size.should eq(3)

    count_queries { loaded.map { |author| bodies(author) } }.should be_empty
    loaded.map { |author| bodies(author) }.should eq([[["a1-x", "a1-y"], [] of String], [["b1-x"]]])
  end

  it "loads three levels through arrays and named tuples" do
    loaded = [] of NpAuthor
    count_queries { loaded = authors(NpAuthor.preload(:profile, posts: [:author, {comments: :votes}])) }.size.should eq(6)

    reading = count_queries do
      loaded.each do |author|
        author.profile.try(&.country)
        author.posts.each do |post|
          post.author.try(&.name)
          post.comments.each(&.votes.to_a)
        end
      end
    end
    reading.should be_empty
    loaded.first.posts.to_a.flat_map(&.comments.to_a).sum(&.votes.size).should eq(1)
    loaded.first.profile.try(&.country).should eq("UK")
  end

  it "loads belongs_to then has_many" do
    loaded = [] of NpComment
    count_queries { loaded = NpComment.order_by(body: :asc).preload(post: :comments).all }.size.should eq(3)

    count_queries { loaded.map(&.post.try(&.comments.size)) }.should be_empty
    loaded.map(&.post.try(&.comments.size)).should eq([2, 2, 1])
  end

  it "loads has_one then belongs_to" do
    loaded = [] of NpAuthor
    count_queries { loaded = authors(NpAuthor.preload(profile: :author)) }.size.should eq(3)

    count_queries { loaded.map(&.profile.try(&.author.try(&.name))) }.should be_empty
    loaded.map(&.profile.try(&.author.try(&.name))).should eq(["ada", nil])
  end

  it "loads below a through association" do
    loaded = [] of NpAuthor
    # The authors, the through posts, the comments, the votes.
    count_queries { loaded = authors(NpAuthor.preload(comments: :votes)) }.size.should eq(4)

    count_queries { loaded.map { |author| author.comments.to_a.sum(&.votes.size) } }.should be_empty
    loaded.map { |author| author.comments.to_a.sum(&.votes.size) }.should eq([1, 0])
  end

  it "reads a first name repeated across paths once" do
    loaded = [] of NpAuthor
    queries = count_queries { loaded = authors(NpAuthor.preload(:posts, posts: :comments).preload(posts: :author)) }
    queries.count(&.includes?("FROM np_posts")).should eq(1)
    queries.size.should eq(4)
    count_queries { loaded.map { |author| bodies(author) } }.should be_empty
  end

  it "takes Strings and works on a bound model" do
    loaded = NpAuthor.on(NestedPreloadDB.binding).preload("posts", posts: :comments).order_by(name: :asc).all
    count_queries { loaded.map { |author| bodies(author) } }.should be_empty
  end

  it "runs no nested query when the records have nothing below" do
    NpComment.query.delete_all
    queries = count_queries { authors(NpAuthor.preload(posts: {comments: :votes})) }
    queries.size.should eq(3)
  end

  it "preloads a record several parents share once" do
    NpProbe.handed.clear
    shared = NpProbe.new("shared")
    CQL::ActiveRecord::Preloading.nested([shared, NpProbe.new("other"), shared, shared], [[:posts]])
    NpProbe.handed.should eq([["shared", "other"]])
  end

  it "loads below a parent many records share" do
    a1 = NpPost.find_by!(title: "a1")
    20.times { |i| NpComment.new(a1.id!, "more #{i}").save! }
    loaded = [] of NpComment
    count_queries { loaded = NpComment.preload(post: {author: :posts}).all }.size.should eq(4)

    count_queries { loaded.map(&.post.try(&.author.try(&.posts.size))) }.should be_empty
    loaded.map(&.post.try(&.author.try(&.posts.size))).tally.should eq({2 => 22, 1 => 1})
  end

  it "loads below a required belongs_to whose key leads nowhere" do
    NpProfile.new(0_i64, "nowhere").save!
    loaded = NpProfile.order_by(country: :asc).preload(author: :posts).all
    loaded.map(&.country).should eq(["UK", "nowhere"])
    loaded.first.author.posts.size.should eq(2)
  end

  it "loads below the records of a struct root" do
    loaded = NpBadge.preload(author: :posts).all
    count_queries { loaded.first.author.try(&.posts.size).should eq(2) }.should be_empty
  end

  it "loads below a has_one through" do
    loaded = [] of NpComment
    count_queries { loaded = NpComment.order_by(body: :asc).preload(author: :posts).all }.size.should eq(4)

    count_queries { loaded.map(&.author.try(&.posts.size)) }.should be_empty
    loaded.map(&.author.try(&.posts.size)).should eq([2, 2, 1])
  end

  it "loads a many_to_many level and below it" do
    crystal = NpTag.new("crystal").tap(&.save!)
    NpPost.all.each { |post| NpTagging.new(post.id!, crystal.id!).save! }
    loaded = [] of NpAuthor
    # The authors, their posts, the posts' join rows and tags, the tags' join rows.
    count_queries { loaded = authors(NpAuthor.preload(posts: {tags: :taggings})) }.size.should eq(5)

    count_queries { loaded.map(&.posts.to_a.sum { |post| post.tags.to_a.sum(&.taggings.size) }) }.should be_empty
    loaded.map(&.posts.to_a.sum { |post| post.tags.to_a.sum(&.taggings.size) }).should eq([6, 3])
  end

  it "takes Symbols on a bound model" do
    loaded = NpAuthor.on(NestedPreloadDB.binding).preload(:profile, posts: :comments).order_by(name: :asc).all
    count_queries { loaded.map { |author| bodies(author) } }.should be_empty
  end

  it "skips an association declared with cache: false, and refuses to go below it" do
    count_queries { NpVote.preload(:raw_comment).all }.size.should eq(1)
    expect_raises(ArgumentError, /:raw_comment cannot be preloaded/) { NpVote.preload(raw_comment: :votes) }
  end

  it "refuses a name below the first level that the model reached has not, before any query" do
    queries = count_queries do
      expect_raises(ArgumentError, /comentz/) { NpAuthor.preload(posts: :comentz) }
    end
    queries.should be_empty
  end

  it "refuses to go below a struct target" do
    expect_raises(ArgumentError, /NpBadge, a struct/) { NpAuthor.preload(badges: :author) }
    NpAuthor.preload(:badges).all.first.badges.map(&.label).should eq(["first"])
  end

  it "refuses to go below a polymorphic belongs_to" do
    expect_raises(ArgumentError, /:target cannot be preloaded/) { NpVote.preload(target: :author) }
  end
end
