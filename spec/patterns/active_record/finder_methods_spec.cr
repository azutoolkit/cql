require "./spec_helper"

FinderDB = CQL::Schema.define(:finder_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("finder_methods.db")) do
  table :finder_tags do
    primary :id, Int64
    text :name, unique: true
    text :category, default: "general"
    boolean :draft, default: false
    text :note, null: true, default: "unset"
  end
end

# Built only from arguments: find_or_create_by must not need an argument-less initializer.
class FinderArgsTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: FinderDB, table: :finder_tags

  property name : String
  property category : String
  property note : String?

  def initialize(@name : String, @category : String)
  end
end

class FinderTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: FinderDB, table: :finder_tags

  class_property saved_names = [] of String

  property name : String = ""
  property category : String = "general"
  property draft : Bool = false

  validate :name, presence: true
  before_save :remember

  def initialize(@name = "", @category = "general", @draft = false)
  end

  def remember
    self.class.saved_names << name
    true
  end
end

class ScopedFinderTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: FinderDB, table: :finder_tags

  default_scope { where(category: "news") }

  property name : String = ""
  property category : String = "general"
  property draft : Bool = false

  def initialize(@name = "", @category = "general", @draft = false)
  end
end

private def tag(name : String, category : String = "general") : FinderTag
  FinderTag.new(name, category).tap(&.save!)
end

describe "take, sole and the find-or-create finders" do
  before_each do
    FinderDB.finder_tags.create!
    FinderTag.saved_names.clear
  end

  after_each { FinderDB.finder_tags.drop! }

  describe "take" do
    it "reads a record, or n, with no order added" do
      FinderTag.take.should be_nil
      tag("a")
      tag("b")
      FinderTag.where(name: "b").take.try(&.name).should eq("b")
      FinderTag.take(5).size.should eq(2)
      FinderTag.where(name: "a").take!.name.should eq("a")
      expect_raises(DB::NoResultsError) { FinderTag.where(name: "z").take! }
      FinderTag.query.take(1).size.should eq(1)
    end
  end

  describe "sole" do
    it "returns the one record and refuses none or more" do
      tag("a", "x")
      tag("b", "x")
      FinderTag.where(name: "a").sole.name.should eq("a")
      FinderTag.find_sole_by(name: "b").name.should eq("b")
      FinderTag.find_sole_by({"name" => "b"} of String | Symbol => DB::Any | Array(DB::Any)).name.should eq("b")
      expect_raises(DB::NoResultsError) { FinderTag.find_sole_by(name: "z") }
      expect_raises(CQL::SoleRecordExceeded, "expected one record, found more") { FinderTag.where(category: "x").sole }
      FinderTag.where(category: "x").limit(1).sole.category.should eq("x")
    end
  end

  describe "build and create_with" do
    it "takes the relation's equality conditions, then create_with, then the fields" do
      record = FinderTag.where(category: "news").where(draft: true).build(name: "a")
      {record.name, record.category, record.draft}.should eq({"a", "news", true})
      record.new_record?.should be_true

      record = FinderTag.where(category: "news").create_with(category: "sport", draft: true).build(name: "b")
      {record.category, record.draft}.should eq({"sport", true})
      FinderTag.create_with(category: "sport").build(name: "c", category: "tech").category.should eq("tech")
    end

    it "skips ranges, lists, OR groups, negations and other tables" do
      relation = FinderTag.where(name: ["a", "b"]).where { (category == "x") | (category == "y") }.where.not(draft: true)
      record = relation.build(name: "c")
      {record.category, record.draft}.should eq({"general", false})
      FinderTag.where { category == "typed" }.build.category.should eq("typed")
    end

    it "merges successive calls, and nil drops them" do
      FinderTag.create_with(category: "a").create_with(draft: true).build.draft.should be_true
      FinderTag.create_with(category: "a").create_with(draft: true).build.category.should eq("a")
      FinderTag.create_with(category: "a").create_with(nil).build.category.should eq("general")
      FinderTag.where(name: "x").merge(FinderTag.create_with(category: "m")).build.category.should eq("m")
      FinderTag.create_with(category: "m").none.build.category.should eq("m")
    end
  end

  describe "find_or_initialize_by" do
    it "finds, or builds an unsaved record" do
      tag("a")
      FinderTag.find_or_initialize_by(name: "a").persisted?.should be_true
      record = FinderTag.where(category: "news").create_with(draft: true).find_or_initialize_by(name: "b")
      {record.new_record?, record.category, record.draft}.should eq({true, "news", true})
      FinderTag.count.should eq(1)
    end
  end

  describe "find_or_create_by" do
    it "finds, or inserts a record with the relation's attributes" do
      tag("a")
      FinderTag.find_or_create_by(name: "a").id.should eq(FinderTag.find_by!(name: "a").id)
      created = FinderTag.where(category: "news").create_with(draft: true).find_or_create_by(name: "b")
      reloaded = FinderTag.find_by!(name: "b")
      {reloaded.category, reloaded.draft, created.persisted?}.should eq({"news", true, true})
      FinderTag.saved_names.should eq(["a"])
      FinderTag.find_or_create_by({:name => "d"} of Symbol => DB::Any).persisted?.should be_true
    end

    it "inserts only the attributes it has, so column defaults apply and the row is read back" do
      created = FinderArgsTag.where(category: "args").find_or_create_by(name: "a")
      {created.category, created.note}.should eq({"args", "unset"})
      FinderArgsTag.find_or_create_by(name: "a").id.should eq(created.id)
    end

    it "takes a where(column: nil) condition as a nil attribute" do
      FinderArgsTag.where(note: nil).where(category: "n").find_or_create_by(name: "z").note.should be_nil
    end

    it "creates and re-reads through the relation's binding" do
      FinderDB.with_connection do |connection|
        connection.transaction do |tx|
          tags = FinderTag.on(tx)
          tags.find_or_create_by(name: "t").binding.should_not be_nil
          tags.query.create_or_find_by(name: "t").name.should eq("t")
          tx.rollback
        end
      end
      FinderTag.count.should eq(0)
    end

    it "inserts without validations, as create! does; find_or_initialize_by and save! run them" do
      FinderTag.find_or_create_by(name: "").persisted?.should be_true
      expect_raises(CQL::ActiveRecord::Validations::ValidationError, "name must be present") do
        FinderTag.find_or_initialize_by(name: " ", category: "v").tap(&.name=("")).save!
      end
      FinderTag.count.should eq(1)
    end

    it "gives the new record a default scope's equality conditions" do
      ScopedFinderTag.find_or_create_by(name: "n").category.should eq("news")
      ScopedFinderTag.find_or_create_by(name: "n").id.should eq(ScopedFinderTag.find_by!(name: "n").id)
      FinderTag.count.should eq(1)
    end
  end

  describe "create_or_find_by" do
    it "creates, or reads the row a unique constraint points to" do
      created = FinderTag.create_with(category: "first").create_or_find_by(name: "a")
      created.persisted?.should be_true
      found = FinderTag.create_with(category: "second").create_or_find_by(name: "a")
      {found.id, found.category}.should eq({created.id, "first"})
      FinderTag.count.should eq(1)
    end

    it "keeps an enclosing transaction usable" do
      tag("a")
      FinderDB.transaction do
        FinderTag.create_or_find_by(name: "a").name.should eq("a")
        tag("b")
      end
      FinderTag.count.should eq(2)
    end

    it "raises the constraint error when the conflicting row is not the one asked for" do
      tag("a", "x")
      expect_raises(CQL::RecordNotUnique) do
        FinderTag.where(category: "y").create_or_find_by(name: "a")
      end
    end
  end
end
