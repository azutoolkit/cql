require "./spec_helper"
require "log/spec"

StrictLoadingDB = CQL::Schema.define(:strict_loading_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("strict_loading.db")) do
  table :sl_authors do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :sl_profiles do
    primary :id, Int64, auto_increment: true
    bigint :sl_author_id
    text :country
  end

  table :sl_posts do
    primary :id, Int64, auto_increment: true
    bigint :sl_author_id
    text :title
  end

  table :sl_comments do
    primary :id, Int64, auto_increment: true
    bigint :sl_post_id
    text :body
    references :subject, polymorphic: true, null: true
  end

  table :sl_tags do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :sl_taggings do
    primary :id, Int64, auto_increment: true
    bigint :sl_post_id
    bigint :sl_tag_id
  end
end

class SlTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StrictLoadingDB, table: :sl_tags

  property name : String = ""

  def initialize(@name = "")
  end
end

class SlTagging
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StrictLoadingDB, table: :sl_taggings

  property sl_post_id : Int64 = 0
  property sl_tag_id : Int64 = 0

  def initialize(@sl_post_id = 0_i64, @sl_tag_id = 0_i64)
  end
end

class SlComment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StrictLoadingDB, table: :sl_comments

  property sl_post_id : Int64 = 0
  property body : String = ""
  property subject_id : Int64? = nil
  property subject_type : String? = nil
  belongs_to :post, SlPost, :sl_post_id
  belongs_to :subject, polymorphic: [SlAuthor]

  def initialize(@sl_post_id = 0_i64, @body = "")
  end
end

class SlPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StrictLoadingDB, table: :sl_posts

  property sl_author_id : Int64 = 0
  property title : String = ""
  belongs_to :author, SlAuthor, :sl_author_id
  has_many :comments, SlComment, foreign_key: :sl_post_id, dependent: :destroy
  many_to_many :tags, SlTag, join_through: SlTagging, foreign_key: :sl_post_id, association_foreign_key: :sl_tag_id

  def initialize(@sl_author_id = 0_i64, @title = "")
  end
end

class SlProfile
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StrictLoadingDB, table: :sl_profiles

  property sl_author_id : Int64 = 0
  property country : String = ""

  def initialize(@sl_author_id = 0_i64, @country = "")
  end
end

class SlAuthor
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StrictLoadingDB, table: :sl_authors

  property name : String = ""
  has_many :posts, SlPost, foreign_key: :sl_author_id
  has_many :drafts, SlPost, foreign_key: :sl_author_id, autosave: true
  has_one :profile, SlProfile, foreign_key: :sl_author_id, dependent: :destroy
  has_many :comments, SlComment, through: :posts
  has_one :first_comment, SlComment, through: :posts, source: :comments

  def initialize(@name = "")
  end
end

# Strict unless told otherwise, on the same table as SlPost.
class SlStrictPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StrictLoadingDB, table: :sl_posts
  strict_loading_by_default

  property sl_author_id : Int64 = 0
  property title : String = ""
  belongs_to :author, SlAuthor, :sl_author_id

  def initialize(@sl_author_id = 0_i64, @title = "")
  end
end

class SlStrictSubPost < SlStrictPost
end

struct SlStructPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StrictLoadingDB, table: :sl_posts

  property sl_author_id : Int64 = 0
  property title : String = ""
  belongs_to :author, SlAuthor, :sl_author_id
end

STRICT_LOADING_TABLES = %w[sl_authors sl_profiles sl_posts sl_comments sl_tags sl_taggings]

# ada: a UK profile, post "a1" (comment "hi" about ada, tag "crystal").
private def seed_strict_loading : Nil
  ada = SlAuthor.new("ada").tap(&.save!)
  SlProfile.new(ada.id!, "UK").save!
  post = SlPost.new(ada.id!, "a1").tap(&.save!)
  SlComment.new(post.id!, "hi").tap(&.subject=(ada)).save!
  tag = SlTag.new("crystal").tap(&.save!)
  SlTagging.new(post.id!, tag.id!).save!
end

private def violation(association : String, &) : Nil
  error = expect_raises(CQL::StrictLoadingViolationError) { yield }
  error.association.should eq(association)
end

describe "strict loading" do
  before_each do
    {% for table in STRICT_LOADING_TABLES %}
      StrictLoadingDB.{{ table.id }}.create!
    {% end %}
    seed_strict_loading
  end

  after_each do
    CQL.config.strict_loading_violation = :raise
    {% for table in STRICT_LOADING_TABLES %}
      StrictLoadingDB.{{ table.id }}.drop!
    {% end %}
  end

  it "refuses every lazy association read of a record read through a strict relation, naming it" do
    author = SlAuthor.strict_loading.first!
    author.strict_loading?.should be_true

    error = expect_raises(CQL::StrictLoadingViolationError, /SlAuthor is strict loading, so its :posts association/) do
      author.posts.to_a
    end
    error.model.should eq("SlAuthor")
    violation("profile") { author.profile }
    violation("comments") { author.comments.to_a }
    violation("first_comment") { author.first_comment }

    post = SlPost.strict_loading.first!
    violation("author") { post.author }
    violation("tags") { post.tags.to_a }
    violation("subject") { SlComment.strict_loading.first!.subject }
  end

  it "reads what was preloaded, and makes the preloaded records strict" do
    authors = SlAuthor.strict_loading.preload(:profile, :comments, posts: [:author, :tags]).all
    queries = count_queries do
      author = authors.first
      author.profile.try(&.country).should eq("UK")
      author.comments.map(&.body).should eq(["hi"])
      post = author.posts.first
      post.author.try(&.name).should eq("ada")
      post.tags.map(&.name).should eq(["crystal"])
    end
    queries.should be_empty

    post = authors.first.posts.first
    post.strict_loading?.should be_true
    violation("comments") { post.comments.to_a }
    authors.first.comments.to_a.first.strict_loading?.should be_true
  end

  it "still runs queries written on the association" do
    author = SlAuthor.strict_loading.first!
    author.posts.count.should eq(1)
    author.posts.empty?.should be_false
    author.posts.reload.map(&.title).should eq(["a1"])
    author.comments.where(body: "hi").to_a.size.should eq(1)
  end

  it "keeps a lazy read without an id or a key, and lifts strictness with strict_loading!(false)" do
    SlPost.new(0_i64, "new").strict_loading!.author.should be_nil

    author = SlAuthor.strict_loading.first!.strict_loading!(false)
    author.posts.map(&.title).should eq(["a1"])
  end

  it "makes a loaded record strict with strict_loading!, and keeps relations without it lenient" do
    author = SlAuthor.first!
    author.strict_loading?.should be_false
    author.posts.size.should eq(1)

    author.strict_loading!
    violation("profile") { author.profile }
    SlAuthor.where(name: "ada").strict_loading.strict_loading(false).first!.profile.should_not be_nil
  end

  it "keeps strictness through chain calls, or, and merge" do
    relation = SlAuthor.strict_loading.where(name: "ada")
    relation.strict_loading?.should be_true
    relation.order_by(name: :asc).limit(1).strict_loading?.should be_true
    relation.or(SlAuthor.strict_loading.where(name: "bob")).strict_loading?.should be_true
    relation.unscope(:where).strict_loading?.should be_true
  end

  it "makes every record of a strict_loading_by_default model strict, subclasses too" do
    post = SlStrictPost.first!
    post.strict_loading?.should be_true
    violation("author") { post.author }
    SlStrictPost.first!.strict_loading!(false).author.try(&.name).should eq("ada")

    SlStrictSubPost.strict_loading_by_default?.should be_true
    sub = SlStrictSubPost.new(SlAuthor.first!.id!)
    error = expect_raises(CQL::StrictLoadingViolationError) { sub.author }
    error.model.should eq("SlStrictSubPost")
  end

  it "reads nothing, and refuses nothing, for an owner not saved yet" do
    author = SlAuthor.new("new").strict_loading!
    author.drafts.to_a.should be_empty
    author.comments.to_a.should be_empty
    author.profile.should be_nil
  end

  it "deletes a strict record with dependent: :destroy, preloaded or not" do
    SlPost.strict_loading.first!.delete!.should be_true
    SlComment.count.should eq(0)

    seed_strict_loading
    SlPost.strict_loading.preload(:comments).first!.delete!.should be_true
    SlComment.count.should eq(0)

    author = SlAuthor.strict_loading.first!
    author_id = author.id!
    author.delete!.should be_true
    SlProfile.where(sl_author_id: author_id).count.should eq(0)
  end

  it "keeps the mark out of mass assignment" do
    author = SlAuthor.strict_loading.first!
    author.attributes({:cql_strict_loading => false} of Symbol => DB::Any)
    author.strict_loading?.should be_true
  end

  it "lifts a strict_loading_by_default model through strict_loading(false), alone or combined" do
    SlStrictPost.strict_loading(false).first!.strict_loading?.should be_false
    SlStrictPost.strict_loading(false).where(title: "a1").first!.author.try(&.name).should eq("ada")
    SlStrictPost.where(title: "a1").or(SlStrictPost.strict_loading(false).where(title: "b")).first!.strict_loading?.should be_false
    SlStrictPost.strict_loading(false).or(SlStrictPost.strict_loading.where(title: "b")).first!.strict_loading?.should be_true
    SlStrictPost.where(title: "a1").first!.strict_loading?.should be_true
  end

  it "makes preloaded records strict at every level and for each kind of association" do
    comments = SlComment.strict_loading.preload(:subject, post: :author).all
    comment = comments.first
    comment.subject.as(SlAuthor).strict_loading?.should be_true
    author = comment.post.not_nil!.author.not_nil!
    author.strict_loading?.should be_true
    violation("profile") { author.profile }

    author = SlAuthor.strict_loading.preload(:first_comment).first!
    author.first_comment.not_nil!.strict_loading?.should be_true
  end

  it "lets a strict through: has_many reload, and answers first and all as queries" do
    author = SlAuthor.strict_loading.first!
    author.comments.reload.to_a.map(&.body).should eq(["hi"])
    author.comments.reload.loaded?.should be_true

    author = SlAuthor.strict_loading.first!
    author.comments.first.try(&.body).should eq("hi")
    author.comments.all.size.should eq(1)
  end

  it "keeps strictness on a bound handle's unscoped relation" do
    SlAuthor.on(StrictLoadingDB.binding).strict_loading.unscoped.first!.strict_loading?.should be_true
  end

  it "logs and reads instead of raising when told to" do
    CQL.config.strict_loading_violation = :log
    author = SlAuthor.strict_loading.first!
    Log.capture("cql.strict_loading") do |logs|
      author.posts.map(&.title).should eq(["a1"])
      author.profile.try(&.country).should eq("UK")
      logs.check(:warn, /SlAuthor is strict loading, so its :posts association/)
      logs.check(:warn, /:profile association/)
    end
  end

  it "works on a bound model and on struct records" do
    author = SlAuthor.on(StrictLoadingDB.binding).strict_loading.first!
    violation("posts") { author.posts.to_a }

    post = SlStructPost.strict_loading.first!
    post.strict_loading?.should be_true
    violation("author") { post.author }
  end
end
