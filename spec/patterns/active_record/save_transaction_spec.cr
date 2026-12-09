require "./spec_helper"

# After callbacks that fail on demand (`fail_in`), to check that `save` undoes the write they followed.
private module FailsAfterSave
  class_property fail_in : Symbol? = nil

  macro included
    after_create :created
    after_update :updated
    after_save :saved
  end

  private def created
    fail(:after_create)
  end

  private def updated
    fail(:after_update)
  end

  private def saved
    fail(:after_save)
  end

  private def fail(callback : Symbol)
    failure = FailsAfterSave.fail_in
    raise DB::Rollback.new("undo") if failure == :rollback && callback == :after_save
    raise "#{callback} failed" if failure == callback
    failure != :halt
  end
end

private class FailingAfterSaveUser
  include CQL::ActiveRecord::Model(Int32)
  db_context TestDBTransactional, :test_users_transactional
  include FailsAfterSave

  property name : String
  property email : String?

  def initialize(@name : String, @email : String? = nil)
  end
end

private class TrackedFailingAfterSaveUser
  include CQL::ActiveRecord::Model(Int32)
  include CQL::ActiveRecord::DirtyTracking
  db_context TestDBTransactional, :test_users_transactional
  include FailsAfterSave

  property name : String = "" # a default: DirtyTracking's DB::Serializable initializer sets no field itself
  property email : String? = nil

  def initialize(@name : String)
  end
end

private struct FailingAfterSaveStruct
  include CQL::ActiveRecord::Model(Int32)
  db_context TestDBTransactional, :test_users_transactional
  include FailsAfterSave

  property name : String
  property email : String?

  def initialize(@name : String, @email : String? = nil)
  end
end

describe "save and its after callbacks" do
  db = TestDBTransactional.tap(&.build)
  before_each do
    db.exec("DELETE FROM test_users_transactional")
    FailsAfterSave.fail_in = nil
  end

  {:after_create, :after_save}.each do |callback|
    it "inserts nothing when #{callback} raises, and leaves the record new" do
      FailsAfterSave.fail_in = callback
      user = FailingAfterSaveUser.new("Ann")
      expect_raises(Exception, "#{callback} failed") { user.save }
      {FailingAfterSaveUser.count, user.new_record?}.should eq({0, true})
    end
  end

  {:after_update, :after_save}.each do |callback|
    it "keeps the stored values when #{callback} raises on an update" do
      user = FailingAfterSaveUser.new("Ann").tap(&.save!)
      FailsAfterSave.fail_in = callback
      user.name = "Bea"
      expect_raises(Exception, "#{callback} failed") { user.save! }
      FailingAfterSaveUser.find!(user.id!).name.should eq "Ann"
    end
  end

  it "rolls back only its own savepoint inside a transaction" do
    kept = FailingAfterSaveUser.new("Kept")
    db.transaction do
      kept.save!
      FailsAfterSave.fail_in = :after_save
      expect_raises(Exception, "after_save failed") { FailingAfterSaveUser.new("Undone").save! }
    end
    FailingAfterSaveUser.all.map(&.name).should eq ["Kept"]
  end

  it "reports a save a callback rolled back with DB::Rollback as not saved" do
    FailsAfterSave.fail_in = :rollback
    user = FailingAfterSaveUser.new("Ann")
    user.save.should be_false
    expect_raises(CQL::RecordNotSaved) { user.save! }
    {FailingAfterSaveUser.count, user.new_record?}.should eq({0, true})
  end

  it "keeps the row when every callback passes" do
    user = FailingAfterSaveUser.new("Ann")
    user.save.should be_true
    user.name = "Bea"
    user.save!
    FailingAfterSaveUser.find!(user.id!).name.should eq "Bea"
  end

  it "reports an update a callback rolled back with DB::Rollback as not saved" do
    user = FailingAfterSaveUser.new("Ann").tap(&.save!)
    FailsAfterSave.fail_in = :rollback
    user.name = "Bea"
    user.save.should be_false
    expect_raises(CQL::RecordNotSaved) { user.save! }
    FailingAfterSaveUser.find!(user.id!).name.should eq "Ann"
  end

  it "keeps the caller's transaction when a callback raises DB::Rollback inside it" do
    kept = FailingAfterSaveUser.new("Kept")
    db.transaction do
      kept.save!
      FailsAfterSave.fail_in = :rollback
      FailingAfterSaveUser.new("Undone").save.should be_false
    end
    FailingAfterSaveUser.all.map(&.name).should eq ["Kept"]
  end

  it "keeps the row when an after callback returns false" do
    FailsAfterSave.fail_in = :halt
    user = FailingAfterSaveUser.new("Ann")
    user.save.should be_true
    FailingAfterSaveUser.find!(user.id!).name.should eq "Ann"
  end

  it "reports a tracked record's changes as unsaved again, so the next save! sends them" do
    user = TrackedFailingAfterSaveUser.new("Ann").tap(&.save!)
    FailsAfterSave.fail_in = :after_update
    user.name = "Bea"
    expect_raises(Exception, "after_update failed") { user.save! }
    user.changes[:name]?.should eq({"Ann", "Bea"})
    FailsAfterSave.fail_in = nil
    user.save!
    FailingAfterSaveUser.find!(user.id!).name.should eq "Bea"
  end

  it "gives a struct record its id, and takes it back when a callback raises" do
    saved = FailingAfterSaveStruct.new("Ann")
    saved.save!
    saved.id.should eq FailingAfterSaveUser.find_by!(name: "Ann").id
    FailsAfterSave.fail_in = :after_create
    failed = FailingAfterSaveStruct.new("Bea")
    expect_raises(Exception, "after_create failed") { failed.save! }
    {failed.new_record?, FailingAfterSaveUser.count}.should eq({true, 1})
  end

  it "rolls back a savepoint of the transaction a record is bound to" do
    db.with_connection do |connection|
      connection.transaction do |tx|
        users = FailingAfterSaveUser.on(tx)
        users.build(name: "Kept").save!
        FailsAfterSave.fail_in = :after_save
        expect_raises(Exception, "after_save failed") { users.build(name: "Undone").save! }
      end
    end
    FailingAfterSaveUser.all.map(&.name).should eq ["Kept"]
  end

  it "writes as is on a lent connection, which may be inside the caller's transaction" do
    db.with_connection do |connection|
      connection.transaction { FailingAfterSaveUser.on(connection).build(name: "Ann").save!.should be_true }
    end
    FailingAfterSaveUser.all.map(&.name).should eq ["Ann"]
  end

  it "leaves the row to the caller's transaction when a callback raises on a lent connection" do
    db.with_connection do |connection|
      connection.transaction do
        users = FailingAfterSaveUser.on(connection)
        FailsAfterSave.fail_in = :after_save
        expect_raises(Exception, "after_save failed") { users.build(name: "Ann").save! }
        users.count.should eq 1
      end
    end
  end
end
