require "../spec_helper"

# `accepts_nested_attributes_for`: rows of attributes build, change and delete a `has_many` association's records,
# written by the owner's save in one transaction.

NestedDB = CQL::Schema.define(:nested_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("nested.db")) do
  table :nested_lists do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :nested_items do
    primary :id, Int64, auto_increment: true
    text :title, null: true
    bigint :nested_list_id, null: true
  end

  table :nested_notes do
    primary :id, Int64, auto_increment: true
    bigint :nested_item_id, null: true
  end
end

class NestedNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedDB, table: :nested_notes

  property nested_item_id : Int64? = nil

  def initialize(@nested_item_id : Int64? = nil)
  end
end

class NestedItem
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedDB, table: :nested_items

  property title : String? = nil
  property nested_list_id : Int64? = nil

  validate :title, presence: true
  has_many :notes, NestedNote, foreign_key: :nested_item_id, dependent: :restrict_with_error
  before_destroy :deletable?
  before_save :explode

  def explode : Bool
    raise CQL::ActiveRecord::Relations::BaseRelation::RelationError.new("boom") if title == "boom"
    true
  end

  def deletable? : Bool
    title != "pinned"
  end

  def initialize(@title : String? = nil)
  end
end

class NestedList
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedDB, table: :nested_lists

  property name : String = ""
  has_many :items, NestedItem, foreign_key: :nested_list_id, autosave: true
  accepts_nested_attributes_for :items, allow_destroy: true, limit: 5,
    reject_if: ->(row : Hash(Symbol, DB::Any)) {
      raise ArgumentError.new("bad row") if row[:title]? == "raise"
      row[:title]? == "skip"
    }

  def initialize(@name : String = "")
  end
end

# Without allow_destroy.
class NestedKeptList
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestedDB, table: :nested_lists

  property name : String = ""
  has_many :items, NestedItem, foreign_key: :nested_list_id, autosave: true
  accepts_nested_attributes_for :items

  def initialize(@name : String = "")
  end
end

private def rows(*hashes : Hash(Symbol, DB::Any)) : Array(Hash(Symbol, DB::Any))
  hashes.to_a
end

private def titles(list_id) : Array(String?)
  NestedItem.where(nested_list_id: list_id).order(:id).all.map(&.title)
end

describe "accepts_nested_attributes_for" do
  before_each do
    NestedDB.nested_lists.create!
    NestedDB.nested_items.create!
    NestedDB.nested_notes.create!
  end

  after_each do
    NestedDB.nested_notes.drop!
    NestedDB.nested_items.drop!
    NestedDB.nested_lists.drop!
  end

  it "builds records for a new owner and saves them with it" do
    list = NestedList.new("todo")
    list.items_attributes = rows({:title => "a"} of Symbol => DB::Any, {:title => "b"} of Symbol => DB::Any)
    NestedItem.count.should eq(0)
    list.save!
    titles(list.id).should eq(["a", "b"])
  end

  it "changes and deletes existing records by id, and adds new ones, in one save" do
    list = NestedList.new("todo").tap(&.save!)
    first = NestedItem.new("one").tap(&.nested_list_id=(list.id)).tap(&.save!)
    second = NestedItem.new("two").tap(&.nested_list_id=(list.id)).tap(&.save!)

    found = NestedList.find!(list.id!)
    found.items_attributes = rows(
      {:id => first.id, :title => "ONE"} of Symbol => DB::Any,
      {:id => second.id.to_s, :_destroy => "1"} of Symbol => DB::Any,
      {:title => "three"} of Symbol => DB::Any,
    )
    found.items.marked_for_destruction.map(&.id).should eq([second.id])
    found.save!
    titles(list.id).should eq(["ONE", "three"])
    found.items.marked_for_destruction.should be_empty
  end

  it "skips rejected rows and new rows marked for deletion" do
    list = NestedList.new("todo")
    list.items_attributes = rows(
      {:title => "skip"} of Symbol => DB::Any,
      {:title => "kept"} of Symbol => DB::Any,
      {:title => "gone", :_destroy => true} of Symbol => DB::Any,
      {:id => "", :title => "blank id"} of Symbol => DB::Any,
    )
    list.save!
    titles(list.id).should eq(["kept", "blank id"])
  end

  it "changes but does not delete without allow_destroy" do
    list = NestedKeptList.new("todo").tap(&.save!)
    item = NestedItem.new("one").tap(&.nested_list_id=(list.id)).tap(&.save!)
    found = NestedKeptList.find!(list.id!)
    found.items_attributes = rows(
      {:id => item.id, :title => "uno", :_destroy => true} of Symbol => DB::Any,
      {:title => "dos", :_destroy => true} of Symbol => DB::Any,
    )
    found.save!
    titles(list.id).should eq(["uno", "dos"])
  end

  it "writes nothing when a nested record is invalid" do
    list = NestedList.new("todo").tap(&.save!)
    item = NestedItem.new("one").tap(&.nested_list_id=(list.id)).tap(&.save!)
    found = NestedList.find!(list.id!)
    found.name = "renamed"
    found.items_attributes = rows(
      {:id => item.id, :_destroy => 1} of Symbol => DB::Any,
      {:title => nil} of Symbol => DB::Any,
    )
    found.save.should be_false
    found.errors[:items].first.should contain("title")
    titles(list.id).should eq(["one"])
    NestedList.find!(list.id!).name.should eq("todo")
  end

  it "writes nothing when a marked record refuses its delete" do
    list = NestedList.new("todo").tap(&.save!)
    pinned = NestedItem.new("pinned").tap(&.nested_list_id=(list.id)).tap(&.save!)
    found = NestedList.find!(list.id!)
    found.items_attributes = rows(
      {:title => "new"} of Symbol => DB::Any,
      {:id => pinned.id, :_destroy => true} of Symbol => DB::Any,
    )
    found.save.should be_false
    found.errors[:items].should eq(["items could not be deleted"])
    titles(list.id).should eq(["pinned"])
    found.items.marked_for_destruction.map(&.id).should eq([pinned.id])
    found.items.built.map(&.title).should eq(["new"])

    found.items.marked_for_destruction.first.title = "free" # a class record: the one the next save deletes
    found.save!
    titles(list.id).should eq(["new"])
  end

  it "puts back a record deleted before a later delete was refused" do
    list = NestedList.new("todo").tap(&.save!)
    first = NestedItem.new("one").tap(&.nested_list_id=(list.id)).tap(&.save!)
    pinned = NestedItem.new("pinned").tap(&.nested_list_id=(list.id)).tap(&.save!)
    found = NestedList.find!(list.id!)
    found.items_attributes = rows(
      {:id => first.id, :_destroy => true} of Symbol => DB::Any,
      {:id => pinned.id, :_destroy => true} of Symbol => DB::Any,
    )
    found.save.should be_false
    titles(list.id).should eq(["one", "pinned"])
    found.items.marked_for_destruction.map(&.id).should eq([first.id, pinned.id])

    found.items.marked_for_destruction.last.title = "free"
    found.save!
    titles(list.id).should be_empty
  end

  it "lets an error a nested record's own save raises out of save" do
    list = NestedList.new("todo")
    list.items_attributes = rows({:title => "boom"} of Symbol => DB::Any)
    expect_raises(CQL::ActiveRecord::Relations::BaseRelation::RelationError, "boom") { list.save }
  end

  it "turns a restrict_with_error refusal into an error on the association" do
    list = NestedList.new("todo").tap(&.save!)
    item = NestedItem.new("one").tap(&.nested_list_id=(list.id)).tap(&.save!)
    NestedNote.new(item.id).save!
    found = NestedList.find!(list.id!)
    found.items_attributes = rows({:id => item.id, :_destroy => true} of Symbol => DB::Any)
    found.save.should be_false
    found.errors[:items].first.should start_with("items could not be deleted: ")
    titles(list.id).should eq(["one"])
  end

  it "deletes once when the owner is saved twice in one transaction" do
    list = NestedList.new("todo").tap(&.save!)
    item = NestedItem.new("one").tap(&.nested_list_id=(list.id)).tap(&.save!)
    found = NestedList.find!(list.id!)
    NestedDB.transaction do
      found.items_attributes = rows({:id => item.id, :_destroy => true} of Symbol => DB::Any)
      found.save!
      found.name = "again"
      found.save!
    end
    titles(list.id).should be_empty
    NestedList.find!(list.id!).name.should eq("again")
  end

  it "refuses an id that is not the owner's and too many rows" do
    list = NestedList.new("todo").tap(&.save!)
    other = NestedList.new("other").tap(&.save!)
    stranger = NestedItem.new("x").tap(&.nested_list_id=(other.id)).tap(&.save!)
    found = NestedList.find!(list.id!)
    expect_raises(CQL::RecordNotFound, "NestedItem: a nested row names an id that is not among") do
      found.items_attributes = rows({:title => "first"} of Symbol => DB::Any, {:id => stranger.id, :title => "stolen"} of Symbol => DB::Any)
    end
    found.items.built.should be_empty
    mine = NestedItem.new("mine").tap(&.nested_list_id=(list.id)).tap(&.save!)
    found = NestedList.find!(list.id!)

    expect_raises(ArgumentError, "a nested id may be given in one row only") do
      found.items_attributes = rows({:id => mine.id, :_destroy => true} of Symbol => DB::Any, {:id => mine.id.to_s} of Symbol => DB::Any)
    end
    found.items.marked_for_destruction.should be_empty

    expect_raises(ArgumentError, "bad row") do # a row that raises puts back the rows before it
      found.items_attributes = rows(
        {:id => mine.id, :_destroy => true} of Symbol => DB::Any,
        {:title => "built"} of Symbol => DB::Any,
        {:title => "raise"} of Symbol => DB::Any,
      )
    end
    found.items.marked_for_destruction.should be_empty
    found.items.built.should be_empty
    NestedItem.find!(stranger.id!).title.should eq("x")

    expect_raises(ArgumentError, "at most 5 nested records") do
      list.items_attributes = (1..6).map { |index| {:title => "t#{index}"} of Symbol => DB::Any }
    end
  end

  it "refuses an association without autosave" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class NestedPlain
        include CQL::ActiveRecord::Model(Int64)
        has_many :items, NestedPlain, foreign_key: :id
        accepts_nested_attributes_for :items
      end
      CRYSTAL

    success.should be_false
    error.should contain("`items` needs `has_many :items, ..., autosave: true` declared before it")
  end
end
