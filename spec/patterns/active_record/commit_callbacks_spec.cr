require "./spec_helper"

CommitDB = CQL::Schema.define(:commit_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("commit_callbacks.db")) do
  table :commit_notes do
    primary :id, Int64, auto_increment: true
    text :body
  end

  table :commit_soft_notes do
    primary :id, Int64, auto_increment: true
    text :body
    timestamp :deleted_at, null: true
  end
end

module CommitLog
  class_getter lines = [] of String
end

class CommitNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CommitDB, table: :commit_notes

  property body : String = ""

  after_save :log_after_save
  after_destroy :log_after_destroy
  after_commit :log_commit
  after_commit :log_created, on: :create
  after_commit :log_destroyed, on: :destroy
  after_rollback :log_rollback
  after_rollback :log_update_rollback, on: :update

  def initialize(@body = "")
  end

  private def log_after_save
    raise "after_save failed" if body == "fail save"
    CommitLog.lines << "after_save #{body}"
  end

  private def log_after_destroy
    raise "after_destroy failed" if body == "fail destroy"
    raise DB::Rollback.new if body == "quiet destroy"
    CommitLog.lines << "after_destroy #{body}"
  end

  private def log_commit
    CommitLog.lines << "commit #{body}"
    raise "commit callback failed" if body == "fail commit"
  end

  private def log_created
    CommitLog.lines << "commit:create #{body}"
  end

  private def log_destroyed
    CommitLog.lines << "commit:destroy #{body} (id #{id ? "set" : "nil"})"
  end

  private def log_rollback
    CommitLog.lines << "rollback #{body} (id #{id ? "set" : "nil"})"
  end

  private def log_update_rollback
    CommitLog.lines << "rollback:update #{body}"
  end
end

struct CommitValue
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CommitDB, table: :commit_notes

  property body : String = ""

  after_commit :log_commit, on: :create

  def initialize(@body = "")
  end

  private def log_commit
    CommitLog.lines << "value #{id}"
  end
end

class CommitSoftNote
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context schema: CommitDB, table: :commit_soft_notes

  property body : String = ""

  after_destroy :check
  after_commit :log_commit, on: :destroy
  after_rollback :log_rollback, on: :destroy

  def initialize(@body = "")
  end

  private def check
    raise "after_destroy failed" if body == "fail"
  end

  private def log_commit
    CommitLog.lines << "soft commit #{body} (id #{id ? "set" : "nil"})"
  end

  private def log_rollback
    CommitLog.lines << "soft rollback #{body}"
  end
end

class CommitCreateOnly
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CommitDB, table: :commit_notes

  property body : String = ""

  after_commit :noop, on: :create

  private def noop; end
end

describe "after_commit and after_rollback" do
  before_each do
    CommitDB.commit_notes.create!
    CommitDB.commit_soft_notes.create!
    CommitLog.lines.clear
  end

  after_each do
    CommitDB.commit_notes.drop!
    CommitDB.commit_soft_notes.drop!
  end

  it "runs after_commit once save's own transaction commits, after after_save, with on: for the kind of write" do
    note = CommitNote.new("a")
    note.save.should be_true
    CommitLog.lines.should eq(["after_save a", "commit a", "commit:create a"])

    CommitLog.lines.clear
    note.body = "b"
    note.save.should be_true
    CommitLog.lines.should eq(["after_save b", "commit b"])

    CommitLog.lines.clear
    note.delete!.should be_true
    CommitLog.lines.should eq(["after_destroy b", "commit b", "commit:destroy b (id set)"])
    note.id.should be_nil
  end

  it "waits for the outermost commit, and runs after_rollback instead when it rolls back" do
    CommitDB.transaction do
      CommitNote.new("kept").save.should be_true
      CommitLog.lines.should eq(["after_save kept"])
    end
    CommitLog.lines.should eq(["after_save kept", "commit kept", "commit:create kept"])

    CommitLog.lines.clear
    note = CommitNote.new("dropped")
    expect_raises(Exception, "boom") do
      CommitDB.transaction do
        note.save.should be_true
        raise "boom"
      end
    end
    CommitLog.lines.should eq(["after_save dropped", "rollback dropped (id nil)"])
    note.new_record?.should be_true
    CommitNote.count.should eq(1)
  end

  it "runs after_rollback for a savepoint that rolled back and after_commit only for what the outer one kept" do
    CommitDB.transaction do
      CommitNote.new("outer").save.should be_true
      CommitDB.transaction do
        CommitNote.new("inner").save.should be_true
        raise DB::Rollback.new
      end
    end
    CommitLog.lines.should eq([
      "after_save outer", "after_save inner", "rollback inner (id nil)",
      "commit outer", "commit:create outer",
    ])
    CommitNote.all.map(&.body).should eq(["outer"])
  end

  it "runs after_rollback when an after_* callback raises, with the update's on: callback" do
    note = CommitNote.new("x")
    note.save.should be_true
    CommitLog.lines.clear
    note.body = "fail save"
    expect_raises(Exception, "after_save failed") { note.save }
    CommitLog.lines.should eq(["rollback fail save (id set)", "rollback:update fail save"])
    CommitNote.find!(note.id!).body.should eq("x")
  end

  it "rolls a delete back when after_destroy raises, and the record keeps its id" do
    note = CommitNote.new("fail destroy")
    note.save.should be_true
    CommitLog.lines.clear
    expect_raises(Exception, "after_destroy failed") { note.delete! }
    CommitNote.count.should eq(1)
    note.id.should_not be_nil
    CommitLog.lines.should eq(["rollback fail destroy (id set)"])
  end

  it "answers false when after_destroy raises DB::Rollback, keeping the row" do
    note = CommitNote.new("quiet destroy")
    note.save.should be_true
    note.delete!.should be_false
    CommitNote.count.should eq(1)
    note.id.should_not be_nil
  end

  it "logs an after_commit that raises instead of raising, skipping the record's later ones: the row is committed" do
    note = CommitNote.new("fail commit")
    note.save.should be_true
    CommitLog.lines.should eq(["after_save fail commit", "commit fail commit"])
    CommitNote.count.should eq(1)
  end

  it "runs Schema#on_commit at once outside a transaction and after the commit inside one" do
    CommitDB.on_commit { CommitLog.lines << "now" }
    CommitDB.transaction do
      CommitDB.on_commit { CommitLog.lines << "later" }
      CommitLog.lines << "inside"
    end
    CommitDB.transaction do
      CommitDB.on_commit { CommitLog.lines << "never" }
      raise DB::Rollback.new
    end
    CommitLog.lines.should eq(["now", "inside", "later"])
  end

  it "runs a struct record's after_commit with the id it got" do
    value = CommitValue.new("v")
    value.save.should be_true
    CommitLog.lines.should eq(["value #{value.id}"])
  end

  it "counts after_commit / after_rollback for a destroy as destroy callbacks" do
    CommitNote.destroy_callbacks?.should be_true
    CommitCreateOnly.destroy_callbacks?.should be_false
  end

  it "runs a soft delete and force_delete! in one transaction with their commit and rollback callbacks" do
    note = CommitSoftNote.new("s")
    note.save.should be_true
    note.delete!.should be_true
    CommitLog.lines.should eq(["soft commit s (id set)"])

    CommitLog.lines.clear
    note.force_delete!.should be_true
    CommitLog.lines.should eq(["soft commit s (id set)"])
    note.id.should be_nil
    CommitSoftNote.with_deleted.count.should eq(0)
  end

  it "puts a soft-deleted row back when after_destroy raises" do
    note = CommitSoftNote.new("fail")
    note.save.should be_true
    expect_raises(Exception, "after_destroy failed") { note.delete! }
    note.deleted_at.should be_nil
    CommitSoftNote.count.should eq(1)
    CommitLog.lines.should eq(["soft rollback fail"])
  end

  it "runs after_commit once per save of a record in one transaction" do
    note = CommitNote.new("twice")
    CommitDB.transaction do
      note.save.should be_true
      note.save.should be_true
    end
    CommitLog.lines.count("commit twice").should eq(2)
  end
end
