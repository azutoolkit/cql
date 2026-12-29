require "./spec_helper"
require "../../../src/cql/decimal"

InPlaceDB = CQL::Schema.define(:in_place_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("in_place.db")) do
  table :in_place_posts do
    primary :id, Int64, auto_increment: true
    text :title
    integer :views
    integer :likes, null: true
    double :score
    decimal :balance, precision: 10, scale: 2
    boolean :published
    boolean :pinned, null: true
    integer :stars_no
    timestamp :updated_at, null: true
  end

  table :in_place_notes do
    primary :id, Int64, auto_increment: true
    text :body
    integer :views
    timestamp :deleted_at, null: true
  end

  table :in_place_locked do
    primary :id, Int64, auto_increment: true
    text :title
    integer :views
    integer :lock_version
  end

  table :in_place_tracked do
    primary :id, Int64, auto_increment: true
    text :title
    integer :views
    boolean :published
  end
end

class InPlacePost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: InPlaceDB, table: :in_place_posts

  property title : String = ""
  property views : Int32 = 0
  property likes : Int32?
  property score : Float64 = 0.0
  property balance : BigDecimal = BigDecimal.new(0)
  property published : Bool = false
  property pinned : Bool?
  @[DB::Field(key: "stars_no")]
  property stars : Int32 = 0
  property updated_at : Time?

  validate :title, presence: true

  @[DB::Field(ignore: true)]
  property saves : Int32 = 0

  before_save :count_save

  def initialize(@title = "post")
  end

  private def count_save
    @saves += 1
    true
  end
end

class InPlaceTrackedPost
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: InPlaceDB, table: :in_place_tracked

  property title : String = ""
  property views : Int32 = 0
  property published : Bool = false

  def initialize(@title = "post")
  end
end

class InPlaceLocked
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::OptimisticLocking
  db_context schema: InPlaceDB, table: :in_place_locked
  optimistic_locking

  property title : String = ""
  property views : Int32 = 0
  property lock_version : Int32 = 1

  def initialize(@title = "locked")
  end
end

struct InPlaceNote
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context schema: InPlaceDB, table: :in_place_notes

  property body : String = ""
  property views : Int32 = 0

  def initialize(@body = "")
  end
end

private def stored(post) : InPlacePost
  InPlacePost.find!(post.id!)
end

describe "in-place updates" do
  before_each do
    InPlaceDB.in_place_posts.create!
    InPlaceDB.in_place_notes.create!
    InPlaceDB.in_place_tracked.create!
    InPlaceDB.in_place_locked.create!
  end

  after_each do
    InPlaceDB.in_place_posts.drop!
    InPlaceDB.in_place_notes.drop!
    InPlaceDB.in_place_tracked.drop!
    InPlaceDB.in_place_locked.drop!
  end

  describe "increment, decrement and toggle" do
    it "change the record in memory only, a nil counting as 0 and a nil flag becoming true" do
      post = InPlacePost.new.tap(&.save!)
      post.increment(:views).increment(:views, by: 4).decrement(:likes).toggle(:published).toggle(:pinned)
      post.increment(:score, by: 2).increment(:balance, by: 3).increment(:stars)
      {post.views, post.likes, post.published, post.pinned, post.score, post.balance, post.stars}
        .should eq({5, -1, true, true, 2.0, BigDecimal.new(3), 1})
      stored(post).views.should eq(0)
    end

    it "refuse an attribute of another type or no attribute, naming the ones they take" do
      post = InPlacePost.new
      expect_raises(ArgumentError, "InPlacePost has no numeric attribute :title. Numeric attributes: views, likes, score, balance, stars") do
        post.increment(:title)
      end
      expect_raises(ArgumentError, "InPlacePost has no numeric attribute :saves") { post.increment(:saves) }
      expect_raises(ArgumentError, "InPlacePost has no boolean attribute :views. Boolean attributes: published, pinned") do
        post.toggle(:views)
      end
    end
  end

  describe "increment!, decrement! and toggle!" do
    it "write the column alone, without validations, callbacks or timestamps" do
      post = InPlacePost.new.tap(&.save!)
      saves, stamped = post.saves, stored(post).updated_at
      post.title = "" # invalid, and not written
      post.increment!(:views, by: 3).decrement!(:likes).toggle!(:published).increment!(:stars)
      post.saves.should eq(saves)
      row = stored(post)
      {row.title, row.views, row.likes, row.published, row.stars, row.updated_at}.should eq({"post", 3, -1, true, 1, stamped})
    end

    it "add to the stored value, so concurrent increments all count" do
      post = InPlacePost.new.tap(&.save!)
      other = stored(post)
      post.increment!(:views)
      other.increment!(:views)
      other.views.should eq(1) # its own copy
      stored(post).views.should eq(2)
    end

    it "leave an optimistic lock's version alone, so the record saves afterwards" do
      record = InPlaceLocked.new.tap(&.save!)
      record.increment!(:views).update_columns(title: "in place")
      record.title = "saved"
      record.save!
      stored = InPlaceLocked.find!(record.id!)
      {stored.title, stored.views, stored.lock_version}.should eq({"saved", 1, 2})
    end

    it "raise when the row is gone, leaving the record as it was" do
      post = InPlacePost.new.tap(&.save!)
      InPlacePost.delete!(post.id!)
      expect_raises(CQL::RecordNotFound) { post.increment!(:views) }
      expect_raises(CQL::RecordNotFound) { post.toggle!(:published) }
      {post.views, post.published}.should eq({0, false})
    end

    it "refuse a record that is not saved" do
      expect_raises(CQL::Error, "InPlacePost#increment! needs a saved record") { InPlacePost.new.increment!(:views) }
      expect_raises(CQL::Error, "InPlacePost#toggle! needs a saved record") { InPlacePost.new.toggle!(:published) }
    end

    it "refuse a read-only record" do
      post = InPlacePost.new.tap(&.save!).readonly!
      expect_raises(CQL::ReadOnlyRecord) { post.increment!(:views) }
    end
  end

  describe "update_column and update_columns" do
    it "set and write only the given columns, skipping validations, callbacks and timestamps" do
      post = InPlacePost.new.tap(&.save!)
      saves, stamped = post.saves, stored(post).updated_at
      post.views = 9 # not written
      post.update_columns(title: "", published: true).update_column(:stars_no, 4)
      {post.title, post.published, post.stars, post.saves}.should eq({"", true, 4, saves})
      row = stored(post)
      {row.title, row.published, row.stars, row.views, row.updated_at}.should eq({"", true, 4, 0, stamped})
    end

    it "writes decimals as models write them" do
      post = InPlacePost.new.tap(&.save!)
      post.update_columns(balance: BigDecimal.new("12.34"))
      stored(post).balance.should eq(BigDecimal.new("12.34"))
    end

    it "raises when the row is gone" do
      post = InPlacePost.new.tap(&.save!)
      InPlacePost.delete!(post.id!)
      expect_raises(CQL::RecordNotFound) { post.update_columns(title: "x") }
      post.title.should eq("post")
    end

    it "refuses a decimal the database would round, as saves do, and leaves the record as it was" do
      post = InPlacePost.new.tap(&.save!)
      expect_raises(CQL::SQLiteUnsupportedFeatureError) do
        post.update_columns(title: "x", balance: BigDecimal.new("0.12345678901234567890123"))
      end
      {post.title, post.balance}.should eq({"post", BigDecimal.new(0)})
      stored(post).title.should eq("post")
    end

    it "refuses an attribute that is not a column before writing anything" do
      post = InPlacePost.new.tap(&.save!)
      expect_raises(CQL::UnknownColumnError) { post.update_column(:saves, 5) }
      expect_raises(CQL::UnknownColumnError) { post.update_column(:destroyed, true) }
      expect_raises(CQL::UnknownColumnError) { post.update_columns({:title => "x", :nope => 1} of Symbol => DB::Any) }
      {post.saves, post.destroyed?, post.title}.should eq({1, false, "post"})
      expect_raises(ArgumentError, "does not write its primary key in place") { post.update_column(:id, 9_i64) }
    end
  end

  describe "with dirty tracking" do
    it "takes the written columns as saved and leaves the others changed" do
      post = InPlaceTrackedPost.new.tap(&.save!)
      post.title = "renamed"
      post.increment!(:views).toggle!(:published)
      post.changes.keys.should eq([:title])
      post.update_columns(title: "renamed")
      post.changed?.should be_false
    end
  end

  describe "equality" do
    it "compares saved records by class and primary key" do
      post = InPlacePost.new.tap(&.save!)
      copy = stored(post)
      copy.title = "changed"
      (copy == post).should be_true
      copy.hash.should eq(post.hash)
      [post, copy].uniq.size.should eq(1)
      (InPlacePost.new.tap(&.save!) == post).should be_false
      InPlaceTrackedPost.new.tap(&.save!).id.should eq(post.id) # same key, another class
      InPlaceTrackedPost.find!(post.id!).should_not eq(post)
    end

    it "keeps the type's own equality for records that are not saved" do
      (InPlacePost.new == InPlacePost.new).should be_false
      fresh = InPlacePost.new
      (fresh == fresh).should be_true
      (InPlaceNote.new("a") == InPlaceNote.new("a")).should be_true # a struct compares its values
      (InPlaceNote.new("a") == InPlaceNote.new("b")).should be_false
    end

    it "compares struct records by key too" do
      note = InPlaceNote.new("a")
      note.save!
      copy = InPlaceNote.find!(note.id!)
      copy.body = "b"
      copy.should eq(note)
    end
  end

  describe "in a transaction that rolls back" do
    it "counts the columns as changed again, so the next save writes them" do
      tracked = InPlaceTrackedPost.new.tap(&.save!)
      InPlaceDB.transaction do
        tracked.update_columns(title: "new")
        tracked.increment!(:views, by: 2)
        raise DB::Rollback.new
      end

      tracked.changes.should eq({:title => {"post", "new"}, :views => {0, 2}})
      tracked.save!
      stored = InPlaceTrackedPost.find!(tracked.id!)
      {stored.title, stored.views}.should eq({"new", 2})
    end
  end

  describe "a deleted record" do
    it "refuses save, update!, touch and the in-place writes instead of inserting the row again" do
      post = InPlacePost.new.tap(&.save!)
      post.delete!
      expect_raises(CQL::DestroyedRecord, "InPlacePost was deleted: cannot save it") { post.save }
      expect_raises(CQL::DestroyedRecord) { post.save! }
      expect_raises(CQL::DestroyedRecord) { post.update!(title: "x") }
      expect_raises(CQL::DestroyedRecord) { post.touch }
      expect_raises(CQL::DestroyedRecord) { post.update_columns(title: "x") }
      expect_raises(CQL::DestroyedRecord, "cannot create it") { InPlacePost.create!(post) }
      post.delete!.should be_false
      InPlacePost.count.should eq(0)
    end

    it "lets a soft-deleted record be saved and restored" do
      note = InPlaceNote.new("a")
      note.save!
      note.delete!
      note.destroyed?.should be_true
      note.body = "b"
      note.save!.should be_true
      note.increment!(:views)
      note.restore!
      InPlaceNote.find!(note.id!).views.should eq(1)
    end
  end
end
