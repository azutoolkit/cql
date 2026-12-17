require "./spec_helper"

AroundDB = CQL::Schema.define(:around_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("around_callbacks.db")) do
  table :around_notes do
    primary :id, Int64, auto_increment: true
    text :body
  end

  table :around_soft_notes do
    primary :id, Int64, auto_increment: true
    text :body
    timestamp :deleted_at, null: true
  end
end

class AroundNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AroundDB, table: :around_notes

  property body : String = ""
  @[DB::Field(ignore: true)]
  getter log = [] of String
  @[DB::Field(ignore: true)]
  property block : String = ""

  before_save :log_before_save
  before_create :log_before_create
  around_save :wrap_save
  around_create :wrap_create
  around_update :wrap_update
  after_create :log_after_create
  after_save :log_after_save
  around_save :audit_create, on: :create
  around_destroy :wrap_destroy, unless: :keep_quiet?
  before_destroy :log_before_destroy
  after_destroy :log_after_destroy

  def initialize(@body = "")
  end

  private def keep_quiet? : Bool
    block == "quiet"
  end

  private def wrap_save(&)
    @log << "around_save:before"
    return if block == "save"
    yield
    @log << "around_save:after"
    raise "after the write" if block == "raise"
  end

  private def audit_create(&)
    @log << "audit:create"
    yield
  end

  private def wrap_create(&)
    @log << "around_create:before"
    return if block == "create"
    yield
    @log << "around_create:after (id #{id ? "set" : "nil"})"
  end

  private def wrap_update(&)
    @log << "around_update"
    yield unless block == "update"
  end

  private def wrap_destroy(&)
    @log << "around_destroy:before"
    return if block == "destroy"
    yield
    @log << "around_destroy:after"
  end

  {% for name in %w[before_save before_create after_create after_save before_destroy after_destroy] %}
    private def log_{{ name.id }}
      @log << {{ name }}
    end
  {% end %}
end

class AroundChildNote < AroundNote
  around_save :wrap_child

  private def wrap_child(&)
    @log << "child:before"
    yield
    @log << "child:after"
  end
end

struct AroundValue
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AroundDB, table: :around_notes

  property body : String = ""

  around_create :wrap_create

  def initialize(@body = "")
  end

  private def wrap_create(&)
    yield
  end
end

class AroundSoftNote
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context schema: AroundDB, table: :around_soft_notes

  property body : String = ""
  @[DB::Field(ignore: true)]
  property? hold : Bool = false

  around_destroy :guard

  def initialize(@body = "")
  end

  private def guard(&)
    yield unless hold?
  end
end

class AroundFlagged
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AroundDB, table: :around_notes

  property body : String = ""
  @[DB::Field(ignore: true)]
  getter log = [] of String

  around_save :on_update_only, on: :update
  around_save :when_shouting, if: :shouting?

  def initialize(@body = "")
  end

  private def shouting? : Bool
    body == body.upcase
  end

  private def on_update_only(&)
    @log << "update"
    yield
  end

  private def when_shouting(&)
    @log << "shouting"
    yield
  end
end

describe "around callbacks" do
  before_each do
    AroundDB.around_notes.create!
    AroundDB.around_soft_notes.create!
  end

  after_each do
    AroundDB.around_notes.drop!
    AroundDB.around_soft_notes.drop!
  end

  it "wraps the write: around_save outside around_create, inside before_create and after_save" do
    note = AroundNote.new("hi")
    note.save.should be_true
    note.log.should eq([
      "before_save", "before_create",
      "around_save:before", "audit:create", "around_create:before",
      "around_create:after (id set)", "after_create",
      "around_save:after", "after_save",
    ])
  end

  it "stops the save when an around_save or around_create does not yield" do
    {"save", "create"}.each do |where|
      note = AroundNote.new("hi")
      note.block = where
      note.save.should be_false
      note.new_record?.should be_true
      note.log.should_not contain("after_save")
      expect_raises(CQL::RecordNotSaved) { note.save! }
    end
    AroundNote.count.should eq(0)
  end

  it "wraps an update in around_update, and the on: :create one only on create" do
    note = AroundNote.new("hi")
    note.save.should be_true
    note.log.clear
    note.body = "changed"
    note.save.should be_true
    note.log.should eq(["before_save", "around_save:before", "around_update", "around_save:after", "after_save"])

    note.block = "update"
    note.body = "again"
    note.save.should be_false
    AroundNote.find!(note.id!).body.should eq("changed")
  end

  it "rolls the write back when an around callback raises after yielding" do
    note = AroundNote.new("hi")
    note.block = "raise"
    expect_raises(Exception, "after the write") { note.save }
    AroundNote.count.should eq(0)
  end

  it "wraps the delete in around_destroy, honouring unless:" do
    note = AroundNote.new("hi")
    note.save.should be_true
    note.log.clear
    note.block = "destroy"
    note.delete!.should be_false
    AroundNote.count.should eq(1)
    note.log.should eq(["before_destroy", "around_destroy:before"])

    note.log.clear
    note.block = "quiet"
    note.delete!.should be_true
    note.log.should eq(["before_destroy", "after_destroy"])
    AroundNote.count.should eq(0)
  end

  it "runs a parent's around callbacks outside a subclass's" do
    note = AroundChildNote.new("hi")
    note.save.should be_true
    note.log[2..].should eq([
      "around_save:before", "audit:create", "child:before", "around_create:before",
      "around_create:after (id set)", "after_create", "child:after", "around_save:after", "after_save",
    ])
    AroundNote.new("x").tap(&.save).log.should_not contain("child:before")
  end

  it "keeps the id a struct record gets inside an around callback" do
    value = AroundValue.new("hi")
    value.save.should be_true
    value.id.should_not be_nil
  end

  it "counts around_destroy as a destroy callback" do
    AroundNote.destroy_callbacks?.should be_true
    AroundValue.destroy_callbacks?.should be_false
  end

  it "checks if: and on: :update on around_save" do
    record = AroundFlagged.new("quiet")
    record.save.should be_true
    record.log.should be_empty
    record.body = "LOUD"
    record.save.should be_true
    record.log.should eq(["update", "shouting"])
  end

  it "wraps soft delete! and force_delete! in around_destroy" do
    note = AroundSoftNote.new("hi")
    note.save.should be_true
    note.hold = true
    note.delete!.should be_false
    note.force_delete!.should be_false
    AroundSoftNote.with_deleted.count.should eq(1)
    AroundSoftNote.find!(note.id!).deleted_at.should be_nil

    note.hold = false
    note.delete!.should be_true
    AroundSoftNote.count.should eq(0)
    AroundSoftNote.with_deleted.count.should eq(1)
  end

  it "loads records one by one for delete_all when the only destroy callback is around_destroy" do
    kept = AroundNote.new("kept")
    kept.save.should be_true
    gone = AroundNote.new("gone")
    gone.save.should be_true
    # A loaded record has an empty `block`, so wrap_destroy yields.
    AroundNote.where(body: "gone").delete_all
    AroundNote.count.should eq(1)
  end

  it "runs a block through run_around_callbacks and refuses another event" do
    note = AroundNote.new("hi")
    ran = false
    note.run_around_callbacks(:around_update) { ran = true }.should be_true
    ran.should be_true
    note.log.should eq(["around_update"])
    expect_raises(ArgumentError, "around_sav") { note.run_around_callbacks(:around_sav) { } }
  end
end
