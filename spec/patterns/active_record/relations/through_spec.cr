require "../spec_helper"

ThroughDB = CQL::Schema.define(:through_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("through.db")) do
  table :th_authors do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :th_posts do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :th_author_id, null: true
  end

  table :th_comments do
    primary :id, Int64, auto_increment: true
    text :body
    bigint :th_post_id
  end

  table :th_tags do
    primary :id, Int64, auto_increment: true
    text :name
    integer :uses, default: 0
  end

  table :th_features do
    primary :id, Int64, auto_increment: true
    bigint :th_post_id
    bigint :th_tag_id
  end

  table :th_taggings do
    primary :id, Int64, auto_increment: true
    bigint :th_post_id
    bigint :th_tag_id
    boolean :active, default: true
    timestamp :created_at, null: true
  end

  table :th_boards do
    primary :id, String, auto_increment: false
    text :name
  end

  table :th_board_tags do
    primary :id, Int64, auto_increment: true
    text :th_board_id
    bigint :th_tag_id
  end
end

class ThAuthor
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ThroughDB, table: :th_authors

  property name : String = ""
  has_many :th_posts, ThPost, foreign_key: :th_author_id
  has_many :th_comments, ThComment, through: :th_posts

  def initialize(@name = "")
  end
end

class ThPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ThroughDB, table: :th_posts

  property title : String = ""
  property th_author_id : Int64? = nil
  belongs_to :th_author, ThAuthor
  has_many :th_comments, ThComment, foreign_key: :th_post_id
  has_many :th_taggings, ThTagging, foreign_key: :th_post_id
  has_many :th_tags, ThTag, through: :th_taggings
  has_many :labels, ThTag, through: :th_taggings, source: :th_tag
  has_one :th_feature, ThFeature, foreign_key: :th_post_id
  has_one :feature_tag, ThTag, through: :th_feature, source: :th_tag

  def initialize(@title = "", @th_author_id = nil)
  end
end

class ThComment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ThroughDB, table: :th_comments

  property body : String = ""
  property th_post_id : Int64 = 0_i64
  belongs_to :th_post, ThPost
  has_one :th_author, ThAuthor, through: :th_post
  has_many :siblings, ThComment, through: :th_post, source: :th_comments

  def initialize(@body = "", @th_post_id = 0_i64)
  end
end

class ThTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ThroughDB, table: :th_tags

  property name : String = ""
  property uses : Int32 = 0
  has_many :th_taggings, ThTagging, foreign_key: :th_tag_id
  has_many :th_posts, ThPost, through: :th_taggings

  def initialize(@name = "")
  end
end

class ThFeature
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ThroughDB, table: :th_features

  property th_post_id : Int64 = 0_i64
  property th_tag_id : Int64 = 0_i64
  belongs_to :th_tag, ThTag

  def initialize(@th_post_id = 0_i64, @th_tag_id = 0_i64)
  end
end

class ThEditedPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ThroughDB, table: :th_posts

  property title : String = ""
  property th_author_id : Int64? = nil
  belongs_to :writer, ThAuthor, :th_author_id
  belongs_to :editor, ThAuthor, :th_author_id
end

module ThBlog
  class Post
    include CQL::ActiveRecord::Model(Int64)
    db_context schema: ThroughDB, table: :th_posts

    property title : String = ""
    property th_author_id : Int64? = nil
    has_many :taggings, Tagging, foreign_key: :th_post_id
    has_many :tags, Tag, through: :taggings
  end

  class Tagging
    include CQL::ActiveRecord::Model(Int64)
    db_context schema: ThroughDB, table: :th_taggings

    property th_post_id : Int64 = 0_i64
    property th_tag_id : Int64 = 0_i64
    property active : Bool = true
    belongs_to :tag, Tag, :th_tag_id

    default_scope { where(active: true) }
  end

  class Tag
    include CQL::ActiveRecord::Model(Int64)
    db_context schema: ThroughDB, table: :th_tags

    property name : String = ""
  end
end

class ThTagging
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ThroughDB, table: :th_taggings

  property th_post_id : Int64 = 0_i64
  property th_tag_id : Int64 = 0_i64
  property active : Bool = true
  property created_at : Time? = nil
  belongs_to :th_post, ThPost
  belongs_to :th_tag, ThTag, counter_cache: :uses

  default_scope { where(active: true) }

  def initialize(@th_post_id = 0_i64, @th_tag_id = 0_i64, @active = true)
  end
end

# A UUID-keyed owner and its join model
class ThBoard
  include CQL::ActiveRecord::Model(UUID)
  db_context schema: ThroughDB, table: :th_boards

  property name : String = ""
  has_many :th_board_tags, ThBoardTag, foreign_key: :th_board_id
  has_many :th_tags, ThTag, through: :th_board_tags

  def initialize(@name = "")
  end
end

class ThBoardTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ThroughDB, table: :th_board_tags

  @[DB::Field(converter: CQL::UUIDConverter)]
  property th_board_id : UUID = UUID.empty
  property th_tag_id : Int64 = 0_i64
  belongs_to :th_tag, ThTag

  def initialize
  end
end

private def tag(post : ThPost, tag : ThTag, active = true) : Nil
  ThTagging.new(post.id!, tag.id!, active).save!
end

private def seeded
  ada = ThAuthor.new("Ada").tap(&.save!)
  lin = ThAuthor.new("Lin").tap(&.save!)
  first = ThPost.new("First", ada.id).tap(&.save!)
  second = ThPost.new("Second", ada.id).tap(&.save!)
  third = ThPost.new("Third", lin.id).tap(&.save!)
  orphan = ThPost.new("Orphan").tap(&.save!)
  crystal = ThTag.new("crystal").tap(&.save!)
  sql = ThTag.new("sql").tap(&.save!)
  old = ThTag.new("old").tap(&.save!)
  tag(first, crystal)
  tag(first, sql)
  tag(second, crystal)
  tag(third, sql)
  tag(first, old, active: false)
  ThComment.new("one", first.id!).save!
  ThComment.new("two", second.id!).save!
  ThComment.new("three", third.id!).save!
  {ada: ada, lin: lin, first: first, second: second, third: third, orphan: orphan, crystal: crystal, sql: sql}
end

describe "through associations" do
  before_each do
    {% for table in %w[th_authors th_posts th_comments th_tags th_taggings th_features th_boards th_board_tags] %}
      ThroughDB.{{ table.id }}.create!
    {% end %}
  end

  after_each do
    {% for table in %w[th_authors th_posts th_comments th_tags th_taggings th_features th_boards th_board_tags] %}
      ThroughDB.{{ table.id }}.drop!
    {% end %}
  end

  it "reads has_many through a has_many whose source is a belongs_to, keeping the through model's default scope" do
    data = seeded
    data[:first].th_tags.map(&.name).sort!.should eq(["crystal", "sql"])
    data[:second].th_tags.map(&.name).should eq(["crystal"])
    data[:orphan].th_tags.to_a.should be_empty
    data[:first].labels.map(&.name).sort!.should eq(["crystal", "sql"])
    data[:crystal].th_posts.map(&.title).sort!.should eq(["First", "Second"])
  end

  it "reads has_many through a has_many whose source is a has_many, each target once" do
    data = seeded
    data[:ada].th_comments.map(&.body).sort!.should eq(["one", "two"])
    data[:lin].th_comments.map(&.body).should eq(["three"])
  end

  it "returns a relation that chains, counts and keeps what it read" do
    data = seeded
    tags = data[:first].th_tags
    tags.where(name: "sql").map(&.name).should eq(["sql"])
    tags.count.should eq(2)
    tags.loaded?.should be_false
    tags.to_a.size.should eq(2)
    tags.loaded?.should be_true
    data[:first].th_tags.should be(tags)
    data[:first].reload_th_tags.should_not be(tags)
  end

  it "reads has_one through a belongs_to, nil for an owner without one" do
    data = seeded
    comment = ThComment.where(body: "three").first!
    comment.th_author.try(&.name).should eq("Lin")
    ThComment.new("orphan", data[:orphan].id!).tap(&.save!).th_author.should be_nil
  end

  it "answers an unsaved owner with nothing, without a query" do
    ThPost.new("Draft").th_tags.to_a.should be_empty
  end

  it "preloads with one query for the through rows and one for the targets" do
    data = seeded
    posts = [] of ThPost
    names = [] of Array(String)
    statements = count_queries do
      posts = ThPost.query.preload(:th_tags).order_by(id: :asc).to_a
      names = posts.map(&.th_tags.map(&.name).sort!)
    end
    statements.size.should eq(3)
    names.should eq([["crystal", "sql"], ["crystal"], ["sql"], [] of String])
    posts.all?(&.th_tags.loaded?).should be_true

    authors = ThAuthor.query.preload(:th_comments).order_by(id: :asc).to_a
    authors.map(&.th_comments.map(&.body).sort!).should eq([["one", "two"], ["three"]])

    comments = ThComment.query.preload(:th_author).order_by(id: :asc).to_a
    comments.map { |comment| comment.th_author.try(&.name) }.should eq(["Ada", "Ada", "Lin"])
    data[:first].th_tags.count.should eq(2)
  end

  it "reads a has_many source through a belongs_to, and a has_one through a has_one" do
    data = seeded
    comment = ThComment.where(body: "one").first!
    comment.siblings.map(&.body).should eq(["one"])
    ThComment.new("four", data[:first].id!).save!
    comment.reload_siblings.map(&.body).sort!.should eq(["four", "one"])

    data[:first].feature_tag.should be_nil
    ThFeature.new(data[:first].id!, data[:sql].id!).save!
    data[:first].feature_tag.should be_nil # kept from the first read
    data[:first].reload_feature_tag.try(&.name).should eq("sql")
    ThPost.query.preload(:feature_tag).order_by(id: :asc).map(&.feature_tag.try(&.name)).should eq(["sql", nil, nil, nil])
  end

  it "keeps nothing for an unsaved owner, and forgets what it kept on reload!" do
    data = seeded
    draft = ThPost.new("Draft")
    draft.th_tags.to_a.should be_empty
    draft.save!
    tag(draft, data[:sql])
    draft.th_tags.map(&.name).should eq(["sql"])

    post = data[:second]
    post.th_tags.map(&.name).should eq(["crystal"])
    tag(post, data[:sql])
    post.th_tags.map(&.name).should eq(["crystal"])
    post.reload!
    post.th_tags.map(&.name).sort!.should eq(["crystal", "sql"])
  end

  it "gives a target once however many through rows lead to it, and preloads in chunks like the reader" do
    data = seeded
    tag(data[:first], data[:crystal])
    data[:first].th_tags.map(&.name).sort!.should eq(["crystal", "sql"])

    posts = ThPost.query.order_by(id: :asc).to_a
    ThPost._preload_th_tags(posts, chunk_size: 1)
    posts.map(&.th_tags.map(&.name)).should eq(ThPost.query.order_by(id: :asc).map(&.th_tags.map(&.name)))
    posts.first.th_tags.size.should eq(2)
  end

  it "resolves names written inside a namespace" do
    data = seeded
    ThBlog::Post.find!(data[:first].id!).tags.map(&.name).sort!.should eq(["crystal", "sql"])
    ThBlog::Post.query.preload(:tags).order_by(id: :asc).first!.tags.size.should eq(2)
  end

  it "joins through both steps" do
    seeded
    ThPost.joins(:th_tags).where { th_tags.name == "crystal" }.order_by(id: :asc).map(&.title).should eq(["First", "Second"])
    ThAuthor.joins(:th_comments).where { th_comments.body == "three" }.map(&.name).should eq(["Lin"])
    joined = ThPost.joins(:th_tags, :labels).to_sql
    joined.scan("JOIN th_taggings").size.should eq(1)
    ThPost.joins(:th_taggings, :th_tags).to_sql.scan("JOIN th_taggings").size.should eq(1)
    expect_raises(ArgumentError, "Duplicate alias or table name") do
      ThEditedPost.joins(:writer, :editor).to_a
    end
    expect_raises(ArgumentError, "goes through :th_taggings") do
      ThPost.query.where.missing(:th_tags).to_a
    end
  end

  describe "writers" do
    it "links a saved record with one join row, once, saved with save!" do
      data = seeded
      post = data[:second]
      post.th_tags.map(&.name).should eq ["crystal"]

      post.add_th_tags(data[:sql]).should eq data[:sql]
      post.add_th_tags(data[:sql])
      rows = ThTagging.where(th_post_id: post.id, th_tag_id: data[:sql].id).to_a
      rows.size.should eq 1
      rows.first.created_at.should_not be_nil
      ThTag.find!(data[:sql].id!).uses.should eq 3
      post.th_tags.map(&.name).sort!.should eq ["crystal", "sql"]
    end

    it "links again a record whose only join row is outside the join model's scope" do
      data = seeded
      old = ThTag.find_by!(name: "old")
      data[:first].add_th_tags(old)
      ThTagging.unscoped.where(th_post_id: data[:first].id, th_tag_id: old.id).count.should eq 2
    end

    it "saves new records and links them in one transaction" do
      post = ThPost.new("Post").tap(&.save!)
      tags = post.add_th_tags([ThTag.new("new"), ThTag.new("other")])
      tags.all?(&.persisted?).should be_true
      post.th_tags.map(&.name).sort!.should eq ["new", "other"]
      post.labels.map(&.name).sort!.should eq ["new", "other"]
    end

    it "rolls back the records saved and linked before a link that fails" do
      post = ThPost.new("Post").tap(&.save!)
      first, second = ThTag.new("first"), ThTag.new("second")
      ThroughDB.exec("CREATE TRIGGER no_second BEFORE INSERT ON th_taggings WHEN NEW.th_tag_id = (SELECT id FROM th_tags WHERE name = 'second') BEGIN SELECT RAISE(ABORT, 'no second'); END")
      expect_raises(Exception, "no second") { post.add_th_tags([first, second]) }
      ThTag.count.should eq 0
      ThTagging.unscoped.count.should eq 0
      {first.new_record?, second.new_record?}.should eq({true, true})
    end

    it "reads again the through associations and the join collection over the same rows" do
      data = seeded
      post = data[:second]
      post.labels.map(&.name).should eq ["crystal"]
      post.th_taggings.size.should eq 1
      post.add_th_tags(data[:sql])
      post.labels.map(&.name).sort!.should eq ["crystal", "sql"]
      post.th_taggings.size.should eq 2
    end

    it "removes the join rows of a record, whatever the join model's scope, and leaves the record" do
      data = seeded
      post = data[:first]
      post.th_tags.size.should eq 2
      post.remove_th_tags(data[:sql]).should be_true
      post.remove_th_tags(data[:sql]).should be_false
      post.remove_th_tags(ThTag.find_by!(name: "old")).should be_true
      post.remove_th_tags(ThTag.new("unsaved")).should be_false
      post.th_tags.map(&.name).should eq ["crystal"]
      ThTag.find!(data[:sql].id!).uses.should eq 1
    end

    it "clears every join row of the owner and keeps the counters" do
      data = seeded
      data[:first].clear_th_tags.should eq 3
      data[:first].th_tags.to_a.should be_empty
      data[:second].th_tags.map(&.name).should eq ["crystal"]
      ThTag.find!(data[:crystal].id!).uses.should eq 1
    end

    it "refuses every writer on a new owner" do
      post = ThPost.new("Post")
      tag = ThTag.new("new").tap(&.save!)
      expect_raises(CQL::ActiveRecord::Relations::BaseRelation::UnsavedRecord, "ThPost must be saved") { post.add_th_tags(ThTag.new("x")) }
      expect_raises(CQL::ActiveRecord::Relations::BaseRelation::UnsavedRecord) { post.remove_th_tags(tag) }
      expect_raises(CQL::ActiveRecord::Relations::BaseRelation::UnsavedRecord) { post.clear_th_tags }
      ThTag.count.should eq 1
    end

    it "links and unlinks for a UUID-keyed owner" do
      board = ThBoard.new("board").tap(&.save!)
      tag = ThTag.new("uuid").tap(&.save!)
      board.add_th_tags(tag)
      ThBoardTag.all.map(&.th_board_id).should eq [board.id!]
      board.th_tags.map(&.name).should eq ["uuid"]
      board.remove_th_tags(tag).should be_true
      board.th_tags.to_a.should be_empty
    end

    it "links through a namespaced join model" do
      tag = ThBlog::Tag.find!(ThTag.new("nested").tap(&.save!).id!)
      post = ThBlog::Post.find!(ThPost.new("Post").tap(&.save!).id!)
      post.add_tags(tag)
      post.tags.map(&.name).should eq ["nested"]
    end
  end
end
