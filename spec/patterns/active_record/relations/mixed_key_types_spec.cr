require "../spec_helper"

# An owner and its targets may use different primary key types.
MixedKeysDB = CQL::Schema.define(:mixed_keys_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("mixed_keys.db")) do
  table :mk_shelves do
    primary :id, Int32, auto_increment: true
    text :name
  end

  table :mk_books do
    primary :id, Int64, auto_increment: true
    text :title
    integer :mk_shelf_id, null: true
  end

  table :mk_tags do
    primary :id, Int64, auto_increment: true
    text :label
  end

  table :mk_shelf_tags do
    primary :id, Int64, auto_increment: true
    integer :mk_shelf_id
    bigint :mk_tag_id
  end
end

class MkBook
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: MixedKeysDB, table: :mk_books

  property title : String = ""
  property mk_shelf_id : Int32?

  def initialize(@title : String = "", @mk_shelf_id : Int32? = nil)
  end
end

class MkTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: MixedKeysDB, table: :mk_tags

  property label : String = ""

  def initialize(@label : String = "")
  end
end

class MkShelfTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: MixedKeysDB, table: :mk_shelf_tags

  property mk_shelf_id : Int32?
  property mk_tag_id : Int64?

  def initialize(@mk_shelf_id : Int32? = nil, @mk_tag_id : Int64? = nil)
  end
end

class MkShelf
  include CQL::ActiveRecord::Model(Int32)
  db_context schema: MixedKeysDB, table: :mk_shelves

  property name : String = ""

  has_many :mk_books, MkBook, foreign_key: :mk_shelf_id
  many_to_many :tags, MkTag, join_through: :mk_shelf_tag

  def initialize(@name : String = "")
  end
end

describe "associations between models with different key types" do
  before_each do
    {% for table in %w[mk_shelves mk_books mk_tags mk_shelf_tags] %}
      MixedKeysDB.{{table.id}}.create!
    {% end %}
  end

  after_each do
    {% for table in %w[mk_shelves mk_books mk_tags mk_shelf_tags] %}
      MixedKeysDB.{{table.id}}.drop!
    {% end %}
  end

  it "lists the ids of a has_many collection in the target's key type" do
    shelf = MkShelf.new("Top")
    shelf.save!
    book = shelf.mk_books.create(title: "One")

    shelf.mk_books.ids.should eq([book.id!])
    shelf.mk_books.delete(book.id!).should be_true
  end

  it "lists and replaces the ids of a many_to_many collection in the target's key type" do
    shelf = MkShelf.new("Top")
    shelf.save!
    tag = MkTag.new("classic")
    tag.save!

    shelf.tags.ids = [tag.id!]

    shelf.tags.ids.should eq([tag.id!])
    shelf.tags.all.map(&.label).should eq(["classic"])
    MkShelf.find!(shelf.id!).tags.ids.should eq([tag.id!])
  end
end

describe "assigning a number of another width" do
  it "converts an Int32 for an Int64 attribute instead of dropping it" do
    link = MkShelfTag.new
    link.attributes({:mk_tag_id => 7.as(DB::Any)})

    link.mk_tag_id.should eq(7_i64)
  end

  it "raises when the integer does not fit the attribute" do
    book = MkBook.new("Wide")

    expect_raises(OverflowError) { book.attributes({:mk_shelf_id => Int64::MAX.as(DB::Any)}) }
  end
end

describe "Model.id_from" do
  it "converts an integer to the key's width and ignores other values" do
    MkShelf.id_from(7_i64).should eq(7)
    MkBook.id_from(7).should eq(7_i64)
    MkBook.id_from("7").should be_nil
    MkBook.id_from(nil).should be_nil
  end
end
