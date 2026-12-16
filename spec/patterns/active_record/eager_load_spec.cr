require "./spec_helper"

EagerLoadDB = CQL::Schema.define(:eager_load_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("eager_load.db")) do
  table :el_authors do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :el_profiles do
    primary :id, Int64, auto_increment: true
    bigint :el_author_id
    text :country
  end

  table :el_posts do
    primary :id, Int64, auto_increment: true
    bigint :el_author_id
    text :title
    timestamp :published_at
    timestamp :deleted_at, null: true
  end

  table :el_reviews do
    primary :id, Int64, auto_increment: true
    bigint :el_post_id
    text :body
    timestamp :deleted_at, null: true
  end

  table :el_badges do
    primary :id, Int64, auto_increment: true
    bigint :el_author_id
    text :label
    boolean :active
  end

  table :el_notes do
    primary :id, Int64, auto_increment: true
    bigint :el_author_id
    text :body
  end

  table :el_comments do
    primary :id, Int64, auto_increment: true
    bigint :el_post_id
    text :body
  end

  table :el_tags do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :el_taggings do
    primary :id, Int64, auto_increment: true
    bigint :el_post_id
    bigint :el_tag_id
  end
end

class ElTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLoadDB, table: :el_tags

  property name : String = ""
end

class ElTagging
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLoadDB, table: :el_taggings

  property el_post_id : Int64 = 0
  property el_tag_id : Int64 = 0
end

# Soft deleted reviews and inactive badges are left out by their models' own queries.
class ElReview
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context schema: EagerLoadDB, table: :el_reviews

  property el_post_id : Int64 = 0
  property body : String = ""

  def initialize(@el_post_id = 0_i64, @body = "")
  end
end

class ElBadge
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLoadDB, table: :el_badges
  default_scope { where(active: true) }

  property el_author_id : Int64 = 0
  property label : String = ""
  property active : Bool = true

  def initialize(@el_author_id = 0_i64, @label = "", @active = true)
  end
end

class ElComment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLoadDB, table: :el_comments

  property el_post_id : Int64 = 0
  property body : String = ""

  def initialize(@el_post_id = 0_i64, @body = "")
  end
end

class ElPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLoadDB, table: :el_posts

  property el_author_id : Int64 = 0
  property title : String = ""
  # Not null and stored as text on SQLite: read through the driver's own conversion
  property published_at : Time = Time.utc(2026, 1, 1)
  belongs_to :author, ElAuthor, :el_author_id
  belongs_to :raw_author, ElAuthor, :el_author_id, cache: false
  has_many :comments, ElComment, foreign_key: :el_post_id
  has_many :reviews, ElReview, foreign_key: :el_post_id
  many_to_many :tags, ElTag, join_through: ElTagging, foreign_key: :el_post_id, association_foreign_key: :el_tag_id

  def initialize(@el_author_id = 0_i64, @title = "", @published_at = Time.utc(2026, 1, 1))
  end
end

class ElProfile
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLoadDB, table: :el_profiles

  property el_author_id : Int64 = 0
  property country : String = ""

  def initialize(@el_author_id = 0_i64, @country = "")
  end
end

class ElNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLoadDB, table: :el_notes

  property el_author_id : Int64 = 0
  property body : String = ""

  def initialize(@el_author_id = 0_i64, @body = "")
  end
end

class ElAuthor
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLoadDB, table: :el_authors

  property name : String = ""
  has_many :posts, ElPost, foreign_key: :el_author_id
  has_many :drafts, ElPost, foreign_key: :el_author_id
  has_many :notes, ElNote, foreign_key: :el_author_id
  has_many :badges, ElBadge, foreign_key: :el_author_id
  has_one :profile, ElProfile, foreign_key: :el_author_id
  has_many :comments, ElComment, through: :posts

  def initialize(@name = "")
  end
end

struct ElStructPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EagerLoadDB, table: :el_posts

  property el_author_id : Int64 = 0
  property title : String = ""
  belongs_to :author, ElAuthor, :el_author_id
end

EAGER_LOAD_TABLES = %w[el_authors el_profiles el_posts el_notes el_comments el_tags el_taggings el_reviews el_badges]

# ada: profile UK, posts "a1" (2026-03-04) and "a2", notes "n1" and "n2", comment "hi" on a1.
# bob: no profile, no post, no note.
private def seed_eager_load : Nil
  ada = ElAuthor.new("ada").tap(&.save!)
  ElAuthor.new("bob").save!
  ElProfile.new(ada.id!, "UK").save!
  a1 = ElPost.new(ada.id!, "a1", Time.utc(2026, 3, 4, 5, 6, 7)).tap(&.save!)
  ElPost.new(ada.id!, "a2").save!
  ElNote.new(ada.id!, "n1").save!
  ElNote.new(ada.id!, "n2").save!
  ElComment.new(a1.id!, "hi").save!
end

describe "eager_load" do
  before_each do
    {% for table in EAGER_LOAD_TABLES %}
      EagerLoadDB.{{ table.id }}.create!
    {% end %}
    seed_eager_load
  end

  after_each do
    {% for table in EAGER_LOAD_TABLES %}
      EagerLoadDB.{{ table.id }}.drop!
    {% end %}
  end

  it "reads the records and their has_many and has_one associations in one joined query" do
    authors = [] of ElAuthor
    queries = count_queries { authors = ElAuthor.eager_load(:posts, :profile).order_by(name: :asc).all }
    queries.size.should eq(1)
    queries.first.should contain("LEFT JOIN")

    reading = count_queries do
      authors.map(&.name).should eq(["ada", "bob"])
      ada, bob = authors
      ada.posts.map(&.title).sort!.should eq(["a1", "a2"])
      ada.posts.to_a.find! { |post| post.title == "a1" }.published_at.should eq(Time.utc(2026, 3, 4, 5, 6, 7))
      ada.profile.try(&.country).should eq("UK")
      bob.posts.to_a.should be_empty
      bob.profile.should be_nil
    end
    reading.should be_empty
  end

  it "reads belongs_to targets, one record for the owners that share one" do
    posts = [] of ElPost
    count_queries { posts = ElPost.eager_load(:author).order_by(title: :asc).all }.size.should eq(1)
    count_queries do
      posts.map { |post| post.author.try(&.name) }.should eq(["ada", "ada"])
    end.should be_empty
    posts[0].author.should be(posts[1].author)
  end

  it "loads each record once when two has_many joins multiply the rows" do
    authors = ElAuthor.eager_load(:posts, :notes).where(name: "ada").all
    authors.size.should eq(1)
    authors.first.posts.map(&.title).sort!.should eq(["a1", "a2"])
    authors.first.notes.map(&.body).sort!.should eq(["n1", "n2"])
  end

  it "loads only the associated records a condition on their table keeps" do
    authors = ElAuthor.eager_load(:posts).where { posts.title == "a1" }.all
    authors.map(&.name).should eq(["ada"])
    count_queries { authors.first.posts.map(&.title).should eq(["a1"]) }.should be_empty
  end

  it "keeps the relation's order, and works with first, last, find, a belongs_to limit and Model.on" do
    ElAuthor.eager_load(:posts).order_by(name: :desc).all.map(&.name).should eq(["bob", "ada"])
    ElPost.eager_load(:author).order_by(title: :asc).first.try(&.author.try(&.name)).should eq("ada")
    ElPost.eager_load(:author).order_by(title: :asc).last.try(&.title).should eq("a2")
    ElPost.eager_load(:author).order_by(title: :asc).limit(1).all.map(&.title).should eq(["a1"])
    ElAuthor.eager_load(:profile).order_by(name: :asc).first.try(&.profile.try(&.country)).should eq("UK")

    ada = ElAuthor.find_by!(name: "ada")
    found = ElAuthor.eager_load(:posts).find!(ada.id!)
    count_queries { found.posts.size.should eq(2) }.should be_empty

    bound = ElAuthor.on(CQL::Binding.new(EagerLoadDB)).eager_load(:posts).order_by(name: :asc).all
    count_queries { bound.first.posts.size.should eq(2) }.should be_empty
    ElAuthor.eager_load("posts").order_by(name: :asc).all.first.posts.size.should eq(2)
  end

  it "combines with preload, and attaches eager loaded records to struct owners" do
    authors = ElAuthor.eager_load(:profile).preload(:posts).order_by(name: :asc).all
    count_queries do
      authors.first.profile.try(&.country).should eq("UK")
      authors.first.posts.size.should eq(2)
    end.should be_empty

    posts = ElStructPost.eager_load(:author).order_by(title: :asc).all
    count_queries { posts.map { |post| post.author.try(&.name) }.should eq(["ada", "ada"]) }.should be_empty
  end

  it "makes the eager loaded records strict when the owners are, and reads them without a violation" do
    authors = ElAuthor.strict_loading.eager_load(:posts).order_by(name: :asc).all
    authors.first.posts.size.should eq(2)
    post = authors.first.posts.first
    post.strict_loading?.should be_true
    expect_raises(CQL::StrictLoadingViolationError) { post.comments.to_a }
  end

  it "counts records, not joined rows, in a has_many's limit and offset" do
    authors = [] of ElAuthor
    queries = count_queries { authors = ElAuthor.eager_load(:posts).order_by(name: :asc).limit(1).all }
    queries.size.should eq(2)
    authors.map(&.name).should eq(["ada"])
    count_queries { authors.first.posts.map(&.title).sort!.should eq(["a1", "a2"]) }.should be_empty

    ElAuthor.eager_load(:posts).order_by(name: :asc).offset(1).limit(5).all.map(&.name).should eq(["bob"])
    ElAuthor.eager_load(:posts).order_by(name: :asc).offset(2).all.should be_empty
    ElAuthor.eager_load(:posts).order_by(name: :asc).first.try(&.posts.size).should eq(2)
    ElAuthor.eager_load(:posts).order_by(name: :asc).last.try(&.name).should eq("bob")
    ElAuthor.eager_load(:posts, :notes).where(name: "ada").first!.notes.size.should eq(2)
  end

  it "leaves out what the target model's own query leaves out (soft deletes, default_scope), as preload does" do
    a1 = ElPost.find_by!(title: "a1")
    ElReview.new(a1.id!, "kept").save!
    ElReview.new(a1.id!, "gone").tap(&.save!).delete!
    ada = ElAuthor.find_by!(name: "ada")
    ElBadge.new(ada.id!, "on").save!
    ElBadge.new(ada.id!, "off", false).save!

    ElPost.eager_load(:reviews).where(title: "a1").first!.reviews.map(&.body).should eq(["kept"])
    ElPost.preload(:reviews).where(title: "a1").first!.reviews.map(&.body).should eq(["kept"])
    ElAuthor.eager_load(:badges).where(name: "ada").first!.badges.map(&.label).should eq(["on"])
  end

  it "reads the owner's selected columns, its key included, and refuses select expressions" do
    authors = ElAuthor.select("name").eager_load(:posts).order_by(name: :asc).all
    authors.map(&.name).should eq(["ada", "bob"])
    authors.first.id.should_not be_nil
    authors.first.posts.size.should eq(2)

    expect_raises(ArgumentError, /cannot be combined with aliased columns/) do
      ElAuthor.select(name: :full_name).eager_load(:posts).all
    end
    expect_raises(ArgumentError, /eager_load is not supported after a partial select/) do
      ElAuthor.select(:name).eager_load(:posts)
    end
  end

  it "counts records, and reads none for limit 0, a has_one's duplicates and in batches" do
    ElAuthor.eager_load(:posts).count.should eq(2)
    ElAuthor.eager_load(:posts).where(name: "ada").count.should eq(1)
    ElAuthor.eager_load(:posts).limit(0).all.should be_empty
    ElAuthor.eager_load(:posts).limit(1).count.should eq(1)
    ElAuthor.eager_load(:posts).offset(1).limit(5).count.should eq(1)

    ada = ElAuthor.find_by!(name: "ada")
    ElProfile.new(ada.id!, "FR").save!
    ElAuthor.eager_load(:profile).order_by(name: :asc).limit(2).all.map(&.name).should eq(["ada", "bob"])

    names = [] of String
    ElAuthor.eager_load(:posts).find_each(batch_size: 1) { |author| names << "#{author.name}:#{author.posts.size}" }
    names.sort!.should eq(["ada:2", "bob:0"])
  end

  it "merges, ors and ands eager loaded relations, joining each table once" do
    merged = ElAuthor.eager_load(:posts).where(name: "ada").merge(ElAuthor.eager_load(:posts))
    count_queries { merged.all.first.posts.size.should eq(2) }.size.should eq(1)
    ElAuthor.eager_load(:posts).where(name: "ada").or(ElAuthor.eager_load(:posts).where(name: "bob"))
      .order_by(name: :asc).all.map(&.posts.size).should eq([2, 0])
    expect_raises(ArgumentError, /eager_load/) do
      ElAuthor.eager_load(:posts).or(ElAuthor.left_joins(:posts))
    end
    # A join of the same table with another condition is not the eager load's join: it is kept, and the query fails
    other = ElAuthor.eager_load(:posts).merge(ElAuthor.joins(:posts) { posts.title == "a2" })
    other.query.joins.size.should eq(2)
  end

  it "refuses associations it cannot join, naming preload" do
    expect_raises(ArgumentError, /ElAuthor's :comments cannot be eager loaded.*preload\(:comments\)/) do
      ElAuthor.eager_load(:comments)
    end
    expect_raises(ArgumentError, /ElPost's :tags cannot be eager loaded/) { ElPost.eager_load(:tags) }
    expect_raises(ArgumentError, /ElPost's :raw_author cannot be eager loaded/) { ElPost.eager_load(:raw_author) }
    expect_raises(ArgumentError, /ElAuthor has no association :postz/) { ElAuthor.eager_load("postz") }
    expect_raises(ArgumentError, /joins el_posts, which is already in the query/) do
      ElAuthor.eager_load(:posts, :drafts)
    end
    expect_raises(ArgumentError, /already in the query/) { ElAuthor.joins(:posts).eager_load(:posts) }
  end

  it "drops the eager loads with the joins, and keeps them through chain calls" do
    plain = count_queries { ElAuthor.eager_load(:posts).unscope(:joins).order_by(name: :asc).all.size.should eq(2) }
    plain.first.should_not contain("JOIN")
    relation = ElAuthor.eager_load(:posts).where(name: "ada")
    loaded = relation.order_by(name: :asc).to_a
    count_queries { loaded.first.posts.size.should eq(2) }.should be_empty
  end
end
