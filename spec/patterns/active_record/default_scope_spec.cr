require "./spec_helper"

DefaultScopeDB = CQL::Schema.define(:default_scope_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("default_scope.db")) do
  table :scoped_articles do
    primary :id, Int64, auto_increment: true
    text :title
    boolean :published
    integer :rank
    bigint :scoped_shelf_id, null: true
    timestamp :deleted_at, null: true
  end

  table :scoped_shelf_articles do
    primary :id, Int64, auto_increment: true
    bigint :shelf_id
    bigint :article_id
  end

  table :scoped_shelves do
    primary :id, Int64, auto_increment: true
    text :name
  end
end

class ScopedArticle
  include CQL::ActiveRecord::Model(Int64)
  db_context DefaultScopeDB, :scoped_articles

  class_property minimum_rank : Int32 = 0

  property title : String = ""
  property published : Bool = false
  property rank : Int32 = 0
  property scoped_shelf_id : Int64?

  validate :title, uniqueness: true

  default_scope { where(published: true) }
  default_scope { where { rank >= ScopedArticle.minimum_rank }.order_by(rank: :asc) }

  def initialize(@title : String = "", @published : Bool = false, @rank : Int32 = 0)
  end
end

class ScopedShelf
  include CQL::ActiveRecord::Model(Int64)
  db_context DefaultScopeDB, :scoped_shelves

  property name : String = ""

  has_many :articles, ScopedArticle, foreign_key: :scoped_shelf_id, dependent: :delete_all

  def initialize(@name : String = "")
  end
end

class DestroyingScopedShelf
  include CQL::ActiveRecord::Model(Int64)
  db_context DefaultScopeDB, :scoped_shelves

  property name : String = ""

  has_many :articles, ScopedArticle, foreign_key: :scoped_shelf_id, dependent: :destroy
end

class RestrictingScopedShelf
  include CQL::ActiveRecord::Model(Int64)
  db_context DefaultScopeDB, :scoped_shelves

  property name : String = ""

  has_many :articles, ScopedArticle, foreign_key: :scoped_shelf_id, dependent: :restrict_with_error
end

class ScopedShelfArticle
  include CQL::ActiveRecord::Model(Int64)
  db_context DefaultScopeDB, :scoped_shelf_articles

  property shelf_id : Int64?
  property article_id : Int64?
end

{% for name, strategy in {LinkDestroyingShelf: :destroy, LinkDeletingShelf: :delete_all, LinkKeepingShelf: :nullify} %}
  class {{ name.id }}
    include CQL::ActiveRecord::Model(Int64)
    db_context DefaultScopeDB, :scoped_shelves

    property name : String = ""

    many_to_many :articles, ScopedArticle, join_through: ScopedShelfArticle, foreign_key: :shelf_id,
      association_foreign_key: :article_id, dependent: {{ strategy }}
  end
{% end %}

class SoftScopedArticle
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context DefaultScopeDB, :scoped_articles

  property title : String = ""
  property published : Bool = false
  property rank : Int32 = 0
  property scoped_shelf_id : Int64?

  default_scope { where(published: true) }

  def initialize(@title : String = "", @published : Bool = false, @rank : Int32 = 0)
  end
end

{% for name, strategy in {DestroyingFrame: :destroy, DeletingFrame: :delete, ReleasingFrame: :nullify} %}
  class {{ name.id }}
    include CQL::ActiveRecord::Model(Int64)
    db_context DefaultScopeDB, :scoped_shelves

    property name : String = ""

    has_one :article, ScopedArticle, foreign_key: :scoped_shelf_id, dependent: {{ strategy }}
  end
{% end %}

class AutosavingShelf
  include CQL::ActiveRecord::Model(Int64)
  db_context DefaultScopeDB, :scoped_shelves

  property name : String = ""

  has_many :articles, ScopedArticle, foreign_key: :scoped_shelf_id, autosave: true
end

class LinkAutosavingShelf
  include CQL::ActiveRecord::Model(Int64)
  db_context DefaultScopeDB, :scoped_shelves

  property name : String = ""

  many_to_many :articles, SoftScopedArticle, join_through: ScopedShelfArticle, foreign_key: :shelf_id,
    association_foreign_key: :article_id, autosave: true

  def initialize(@name : String = "")
  end
end

class SoftScopedShelf
  include CQL::ActiveRecord::Model(Int64)
  db_context DefaultScopeDB, :scoped_shelves

  property name : String = ""

  has_many :articles, SoftScopedArticle, foreign_key: :scoped_shelf_id, dependent: :delete_all
end

class BrokenScopeShelf
  include CQL::ActiveRecord::Model(Int64)
  db_context DefaultScopeDB, :scoped_shelves

  property name : String = ""

  default_scope { where { name == raise "boom" } }
end

private def scoped_titles(relation) : Array(String)
  relation.map(&.title)
end

describe "default_scope" do
  before_each do
    DefaultScopeDB.scoped_articles.create!
    DefaultScopeDB.scoped_shelves.create!
    DefaultScopeDB.scoped_shelf_articles.create!
    ScopedArticle.minimum_rank = 0
    DefaultScopeDB.exec("INSERT INTO scoped_shelves (name) VALUES ('Shelf')")
    DefaultScopeDB.exec("INSERT INTO scoped_articles (title, published, rank, scoped_shelf_id) VALUES ('Draft', 0, 1, 1), ('Second', 1, 2, 1), ('First', 1, 1, NULL)")
  end

  after_each do
    DefaultScopeDB.scoped_shelf_articles.drop!
    DefaultScopeDB.scoped_shelves.drop!
    DefaultScopeDB.scoped_articles.drop!
  end

  it "applies to every query, in the order declared" do
    scoped_titles(ScopedArticle.query).should eq(["First", "Second"])
    scoped_titles(ScopedArticle.where(title: "Second")).should eq(["Second"])
    ScopedArticle.count.should eq(2)
    ScopedArticle.find_by(title: "Draft").should be_nil
    ScopedArticle.query.to_sql.should end_with(
      "WHERE (scoped_articles.published = ?) AND (scoped_articles.rank >= ?) ORDER BY scoped_articles.rank ASC")
  end

  it "applies to find, read again on each call" do
    draft = ScopedArticle.unscoped.find_by!(title: "Draft")
    second = ScopedArticle.find_by!(title: "Second")

    ScopedArticle.find(draft.id).should be_nil
    ScopedArticle.find(second.id).try(&.title).should eq("Second")
    ScopedArticle.minimum_rank = 2
    ScopedArticle.find(ScopedArticle.unscoped.find_by!(title: "First").id).should be_nil
    scoped_titles(ScopedArticle.query).should eq(["Second"])
  end

  it "is replaced in part by rewhere and only" do
    scoped_titles(ScopedArticle.rewhere(published: false)).should eq(["Draft"])
    sql = ScopedArticle.only(:where).to_sql
    sql.should_not contain("ORDER BY")
    sql.should contain("WHERE")
    ScopedArticle.only(:where).count.should eq(2)
  end

  it "is lifted by unscoped" do
    scoped_titles(ScopedArticle.unscoped.order_by(title: :asc)).should eq(["Draft", "First", "Second"])
    ScopedArticle.unscoped.count.should eq(3)
  end

  it "stays with with_deleted on a soft-deletable model, and unscoped lifts both" do
    SoftScopedArticle.find_by!(title: "First").delete!

    scoped_titles(SoftScopedArticle.query).should eq(["Second"])
    scoped_titles(SoftScopedArticle.with_deleted.order_by(title: :asc)).should eq(["First", "Second"])
    SoftScopedArticle.unscoped.count.should eq(3)
  end

  it "reads back, reloads and checks uniqueness past the default scope" do
    hidden = ScopedArticle.create!(title: "Hidden", published: false, rank: 5)
    hidden.title.should eq("Hidden")
    hidden.reload!.published.should be_false
    ScopedArticle.new("Also hidden", false, 1).save.should be_true
    ScopedArticle.find(hidden.id).should be_nil

    copy = ScopedArticle.new("Draft", true, 3)
    copy.valid?.should be_false
    copy.errors[:title].should_not be_empty
  end

  it "applies to a has_many collection as to its preload, but not to its dependent delete" do
    shelf = ScopedShelf.find!(1_i64)
    shelf.articles.count.should eq(1)
    shelf.articles_count.should eq(1)
    shelf.articles.where(title: "Draft").exists?.should be_false
    shelf.articles.all(ScopedArticle).map(&.title).should eq(["Second"])
    ScopedShelf.preload(:articles).to_a.first.articles.all(ScopedArticle).map(&.title).should eq(["Second"])

    shelf.delete!
    ScopedArticle.unscoped.where(scoped_shelf_id: 1_i64).count.should eq(0)
  end

  it "is read again each time a has_many collection is" do
    shelf = ScopedShelf.find!(1_i64)
    shelf.articles.count.should eq(1)

    ScopedArticle.minimum_rank = 3
    shelf.articles.count.should eq(0)
    shelf.articles.reload.should be_empty
  end

  it "does not keep a child it hides from dependent: :destroy, clear or :restrict_with_error" do
    shelf = DestroyingScopedShelf.find!(1_i64)
    shelf.articles.size.should eq(1)
    shelf.articles.clear.should eq(2)
    ScopedArticle.unscoped.where(scoped_shelf_id: 1_i64).count.should eq(0)

    DefaultScopeDB.exec("INSERT INTO scoped_articles (title, published, rank, scoped_shelf_id) VALUES ('Hidden', 0, 1, 1)")
    shelf = RestrictingScopedShelf.find!(1_i64)
    shelf.articles_any?.should be_false
    expect_raises(CQL::ActiveRecord::Relations::BaseRelation::RelationError) { shelf.delete! }

    DestroyingScopedShelf.find!(1_i64).delete!
    ScopedArticle.unscoped.where(scoped_shelf_id: 1_i64).count.should eq(0)
  end

  it "applies to a many_to_many collection as to its preload" do
    LinkKeepingShelf.find!(1_i64).articles.ids = ScopedArticle.unscoped.where(scoped_shelf_id: 1_i64).ids
    shelf = LinkKeepingShelf.find!(1_i64)

    shelf.articles_count.should eq(1)
    shelf.articles.map(&.title).should eq(["Second"])
    LinkKeepingShelf.preload(:articles).to_a.first.articles.map(&.title).should eq(["Second"])
  end

  {% for owner in [LinkDestroyingShelf, LinkDeletingShelf] %}
    it "does not keep a many_to_many target it hides from {{ owner.id }}'s clear, remove or delete" do
      link = ->(titles : Array(String)) do
        ids = ScopedArticle.unscoped.where(title: titles).ids
        {{ owner.id }}.find!(1_i64).articles.ids = ids
        {{ owner.id }}.find!(1_i64)
      end

      draft = ScopedArticle.unscoped.find_by!(title: "Draft")
      link.call(["Draft"]).remove_article(draft).should be_true
      ScopedArticle.unscoped.find_by(title: "Draft").should be_nil

      DefaultScopeDB.exec("INSERT INTO scoped_articles (title, published, rank) VALUES ('Hidden', 0, 1), ('Shown', 1, 1)")
      shelf = link.call(["Hidden", "Shown"])
      shelf.articles.size.should eq(1)
      shelf.articles.clear
      ScopedArticle.unscoped.where(title: ["Hidden", "Shown"]).count.should eq(0)

      DefaultScopeDB.exec("INSERT INTO scoped_articles (title, published, rank) VALUES ('Hidden', 0, 1)")
      link.call(["Hidden"]).delete!
      ScopedArticle.unscoped.find_by(title: "Hidden").should be_nil
    end
  {% end %}

  it "does not keep a has_many child it hides from remove" do
    draft = ScopedArticle.unscoped.find_by!(title: "Draft")
    ScopedShelf.find!(1_i64).articles.remove([draft])

    ScopedArticle.unscoped.find_by!(title: "Draft").scoped_shelf_id.should be_nil
  end

  {% for owner in [DestroyingFrame, DeletingFrame, ReleasingFrame] %}
    it "does not keep a has_one child it hides from {{ owner.id }}'s dependent:" do
      ScopedArticle.unscoped.find_by!(title: "Second").delete!
      frame = {{ owner.id }}.find!(1_i64)
      frame.article.should be_nil

      frame.delete!.should be_true
      ScopedArticle.unscoped.where(scoped_shelf_id: 1_i64).count.should eq(0)
      ScopedArticle.unscoped.where(title: "Draft").count.should eq({{ owner.id == "ReleasingFrame" ? 1 : 0 }})
    end
  {% end %}

  it "has a has_one's dependent: cover the child it reads and the hidden ones, not others it could read" do
    DefaultScopeDB.exec("INSERT INTO scoped_articles (title, published, rank, scoped_shelf_id) VALUES ('Third', 1, 3, 1)")
    frame = DestroyingFrame.find!(1_i64)
    frame.article.try(&.title).should eq("Second")

    frame.delete!
    ScopedArticle.unscoped.where(scoped_shelf_id: 1_i64).map(&.title).should eq(["Third"])
  end

  it "keeps a record it hides out of a loaded has_many collection, as a reload does" do
    articles = ScopedShelf.find!(1_i64).articles
    articles.size.should eq(1)

    articles << ScopedArticle.new("Hidden", false, 5)
    articles.create(title: "Hidden too")
    articles.concat([ScopedArticle.new("Hidden as well", false, 5)])
    articles.map(&.title).should eq(["Second"])

    articles << ScopedArticle.new("Shown", true, 5)
    articles.create(title: "Shown too", published: true, rank: 6)
    articles.map(&.title).should eq(["Second", "Shown", "Shown too"])
    articles.reload.map(&.title).should eq(["Second", "Shown", "Shown too"])
    ScopedArticle.unscoped.where(scoped_shelf_id: 1_i64).count.should eq(7)
  end

  it "keeps a record it hides out of a loaded many_to_many collection" do
    articles = LinkKeepingShelf.find!(1_i64).articles
    articles.all.should be_empty

    articles << ScopedArticle.unscoped.find_by!(title: "Draft")
    articles.create(title: "Hidden")
    articles << ScopedArticle.find_by!(title: "First")
    articles.create(title: "Shown", published: true, rank: 5)
    articles.map(&.title).should eq(["First", "Shown"])
    ScopedShelfArticle.where(shelf_id: 1_i64).count.should eq(4)
  end

  it "keeps a record it hides out of a loaded collection that saved it with its owner" do
    shelf = AutosavingShelf.find!(1_i64)
    shelf.articles.size.should eq(1)
    shelf.articles.build(title: "Hidden")
    shelf.articles.build(title: "Shown", published: true, rank: 5)
    shelf.save!

    shelf.articles.built.should be_empty
    shelf.articles.map(&.title).should eq(["Second", "Shown"])
    ScopedArticle.unscoped.where(scoped_shelf_id: 1_i64).count.should eq(4)
  end

  it "keeps a record built between an autosave and its commit for the next save" do
    shelf = AutosavingShelf.find!(1_i64)
    shelf.articles.size.should eq(1)
    DefaultScopeDB.transaction do
      shelf.articles.build(title: "Saved", published: true, rank: 5)
      2.times { shelf.save! }
      shelf.articles.build(title: "Later", published: true, rank: 6)
    end
    shelf.articles.built.map(&.title).should eq(["Later"])

    shelf.save!
    shelf.articles.map(&.title).should eq(["Second", "Saved", "Later"])
    shelf.articles.reload.map(&.title).should eq(["Second", "Saved", "Later"])
  end

  it "does not link a soft-deleted record again once its autosave committed" do
    article = SoftScopedArticle.find_by!(title: "First")
    article.delete!
    shelf = LinkAutosavingShelf.new
    shelf.articles << article
    shelf.save!
    shelf.articles.built.should be_empty

    shelf.articles.delete(article)
    shelf.save!
    ScopedShelfArticle.count.should eq(0)
  end

  it "soft deletes a soft-deletable child the default scope hides, through dependent: :delete_all" do
    SoftScopedShelf.find!(1_i64).delete!

    SoftScopedArticle.unscoped.where(scoped_shelf_id: 1_i64).where.not(deleted_at: nil).count.should eq(2)
  end

  it "names the default scope when its block raises" do
    expect_raises(CQL::ActiveRecord::Scopes::ScopeError, "default_scope") { BrokenScopeShelf.query }
  end
end

describe "default_scope at compile time" do
  it "refuses a default_scope declared in a subclass of the model" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://:memory:") do
        table :posts do
          primary :id, Int64
          boolean :published
        end
      end

      class Post
        include CQL::ActiveRecord::Model(Int64)
        db_context AppDB, :posts
        property published : Bool = false
      end

      class Featured < Post
        default_scope { where(published: true) }
      end
      CRYSTAL

    success.should be_false
    error.should contain("default_scope: declare it on Post, the model class; Featured is a subclass of it")
  end
end
