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
