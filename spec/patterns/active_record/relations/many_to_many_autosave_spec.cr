require "../spec_helper"

# `many_to_many ..., autosave: true`: records built or added with `<<` are saved and linked by the owner's save, in
# its transaction, with the loaded records that changed.

TagSaveDB = CQL::Schema.define(:tag_save_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("tag_save.db")) do
  table :ts_articles do
    primary :id, Int64, auto_increment: true
    text :title
  end

  table :ts_tags do
    primary :id, Int64, auto_increment: true
    text :name, null: true
  end

  table :ts_articles_tags do
    primary :id, Int64, auto_increment: true
    bigint :ts_article_id
    bigint :ts_tag_id
  end

  table :ts_labels do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :ts_articles_labels do
    primary :id, Int64, auto_increment: true
    bigint :ts_article_id
    bigint :ts_label_id
  end
end

struct TsLabel
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TagSaveDB, table: :ts_labels

  property name : String = ""

  def initialize(@name : String = "")
  end
end

struct TsArticlesLabel
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TagSaveDB, table: :ts_articles_labels

  property ts_article_id : Int64? = nil
  property ts_label_id : Int64? = nil

  def initialize(@ts_article_id : Int64? = nil, @ts_label_id : Int64? = nil)
  end
end

class TsTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TagSaveDB, table: :ts_tags

  property name : String? = nil
  validate :name, presence: true

  def initialize(@name : String? = nil)
  end
end

class TsArticlesTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TagSaveDB, table: :ts_articles_tags

  property ts_article_id : Int64? = nil
  property ts_tag_id : Int64? = nil

  def initialize(@ts_article_id : Int64? = nil, @ts_tag_id : Int64? = nil)
  end
end

class TsArticle
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TagSaveDB, table: :ts_articles

  property title : String = ""
  many_to_many :ts_tags, TsTag, join_through: TsArticlesTag, autosave: true
  many_to_many :ts_labels, TsLabel, join_through: TsArticlesLabel, autosave: true

  def initialize(@title : String = "")
  end
end

private def tag_names(article) : Array(String?)
  TsArticle.find!(article.id!).ts_tags.to_a.map(&.name).sort_by!(&.to_s)
end

describe "many_to_many autosave" do
  before_each do
    TagSaveDB.ts_articles.create!
    TagSaveDB.ts_tags.create!
    TagSaveDB.ts_articles_tags.create!
    TagSaveDB.ts_labels.create!
    TagSaveDB.ts_articles_labels.create!
  end

  after_each do
    TagSaveDB.ts_articles_labels.drop!
    TagSaveDB.ts_labels.drop!
    TagSaveDB.ts_articles_tags.drop!
    TagSaveDB.ts_tags.drop!
    TagSaveDB.ts_articles.drop!
  end

  it "saves and links what a new owner built and was given" do
    existing = TsTag.new("crystal").tap(&.save!)
    article = TsArticle.new("Hello")
    article.ts_tags.build(name: "orm")
    article.ts_tags << existing
    article.ts_tags << TsTag.new("sql")
    article.ts_tags.built.size.should eq(3)
    TsArticlesTag.count.should eq(0)

    article.save!
    tag_names(article).should eq(["crystal", "orm", "sql"])
    TsTag.count.should eq(3)
    article.ts_tags.built.should be_empty
  end

  it "answers reads on a new owner as for no records and refuses create without writing" do
    article = TsArticle.new("Hello")
    article.ts_tags.build(name: "orm")
    article.ts_tags.ids.should be_empty
    article.ts_tags.find(name: "orm").should be_empty
    article.ts_tags.find_by(name: "orm").should be_nil
    article.ts_tags.exists?(name: "orm").should be_false
    article.ts_tags.includes?(TsTag.new("x").tap(&.save!)).should be_false
    article.ts_tags_count.should eq(0)
    article.ts_tags_any?.should be_false
    article.ts_tags_include?(TsTag.new("y").tap(&.save!)).should be_false
    article.ts_tags_ids.should be_empty

    queued = TsTag.new("queued")
    article.ts_tags << queued
    article.ts_tags << queued # once
    article.ts_tags.built.size.should eq(2)
    article.ts_tags.delete(queued).should be(queued)
    article.ts_tags.built.map(&.name).should eq(["orm"])
    expect_raises(CQL::ActiveRecord::Relations::BaseRelation::UnsavedRecord) { article.ts_tags.create(name: "now") }
    expect_raises(CQL::ActiveRecord::Relations::BaseRelation::UnsavedRecord) { article.ts_tags.create(TsTag.new("now")) }
    TsTag.where(name: "now").count.should eq(0)
  end

  it "writes create at once on a saved owner, without queuing it" do
    article = TsArticle.new("Hello").tap(&.save!)
    article.ts_tags.create(name: "now")
    article.ts_tags.built.should be_empty
    article.ts_labels.create(name: "struct")
    article.ts_labels.built.should be_empty
    article.save!
    TsLabel.count.should eq(1)
    tag_names(article).should eq(["now"])
  end

  it "saves and links a struct target given to a new owner" do
    article = TsArticle.new("Hello")
    article.ts_labels.build(name: "built")
    article.ts_labels << TsLabel.new("given")
    article.save!
    TsArticle.find!(article.id!).ts_labels.to_a.map(&.name).sort!.should eq(["built", "given"])
    article.ts_labels.built.should be_empty
  end

  it "queues a new record given to a saved owner and joins the loaded records once saved" do
    article = TsArticle.new("Hello").tap(&.save!)
    article.ts_tags.to_a.should be_empty # loaded
    article.ts_tags << TsTag.new("later")
    TsTag.count.should eq(0)
    article.save!
    article.ts_tags.to_a.map(&.name).should eq(["later"])
    tag_names(article).should eq(["later"])
  end

  it "links a saved record to a saved owner at once, as without autosave" do
    article = TsArticle.new("Hello").tap(&.save!)
    tag = TsTag.new("crystal").tap(&.save!)
    article.ts_tags << tag
    article.ts_tags.built.should be_empty
    tag_names(article).should eq(["crystal"])
  end

  it "saves the loaded records that changed" do
    article = TsArticle.new("Hello").tap(&.save!)
    article.ts_tags << TsTag.new("crystal").tap(&.save!)
    found = TsArticle.find!(article.id!)
    found.ts_tags.first.name = "Crystal"
    found.save!
    tag_names(article).should eq(["Crystal"])
  end

  it "writes nothing when a record is not saved" do
    article = TsArticle.new("Hello")
    article.ts_tags.build(name: "orm")
    article.ts_tags.build(name: nil)
    article.save.should be_false
    article.errors[:ts_tags].first.should contain("name")
    article.persisted?.should be_false
    article.ts_tags.ids.should be_empty # the collection is back on a new owner
    TsArticle.count.should eq(0)
    TsTag.count.should eq(0)
    TsArticlesTag.count.should eq(0)
    article.ts_tags.built.size.should eq(2)

    article.ts_tags.built.last.name = "fixed" # a class record: the one the next save saves
    article.save!
    tag_names(article).should eq(["fixed", "orm"])
  end

  it "refuses autosave: values other than true and false and nested attributes" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class TsBad
        include CQL::ActiveRecord::Model(Int64)
        many_to_many :tags, TsBad, join_through: TsBad, autosave: 1
      end
      CRYSTAL
    success.should be_false
    error.should contain("`autosave:` for `tags` is true or false, got 1")

    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class TsNested
        include CQL::ActiveRecord::Model(Int64)
        many_to_many :tags, TsNested, join_through: TsNested, autosave: true
        accepts_nested_attributes_for :tags
      end
      CRYSTAL
    success.should be_false
    error.should contain("`tags` needs `has_many :tags, ..., autosave: true` declared before it")
  end
end
