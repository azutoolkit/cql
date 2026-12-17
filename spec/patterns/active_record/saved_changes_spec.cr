require "./spec_helper"

SavedChangesDB = CQL::Schema.define(:saved_changes_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("saved_changes.db")) do
  table :sc_people do
    primary :id, Int64, auto_increment: true
    text :name
    integer :age
    text :role
    blob :avatar, null: true
    timestamp :updated_at, null: true
  end

  table :sc_locked do
    primary :id, Int64, auto_increment: true
    text :name
    integer :lock_version
  end

  table :sc_notes do
    primary :id, Int64, auto_increment: true
    text :body
  end
end

class ScPerson
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: SavedChangesDB, table: :sc_people

  property name : String = ""
  property age : Int32 = 0
  property role : String = "member"
  property avatar : Bytes? = nil
  property updated_at : Time? = nil

  validate :name, presence: true

  def initialize
  end
end

class ScLocked
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::OptimisticLocking
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: SavedChangesDB, table: :sc_locked
  optimistic_locking

  property name : String = ""
  property lock_version : Int32 = 1

  def initialize
  end
end

struct ScNote
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: SavedChangesDB, table: :sc_notes

  property body : String = ""

  def initialize
  end
end

private def person(name = "Ada", age = 36) : ScPerson
  ScPerson.new.tap do |record|
    record.name = name
    record.age = age
    record.save!
  end
end

describe "saved changes" do
  before_each do
    SavedChangesDB.sc_people.create!
    SavedChangesDB.sc_locked.create!
    SavedChangesDB.sc_notes.create!
  end

  after_each do
    SavedChangesDB.sc_people.drop!
    SavedChangesDB.sc_locked.drop!
    SavedChangesDB.sc_notes.drop!
  end

  it "keeps what an insert wrote, the id and every value that is not nil, and nothing before the first save" do
    record = ScPerson.new
    record.saved_changes.should be_empty
    record.saved_changes?.should be_false
    record.name = "Ada"
    record.save.should be_true

    changes = record.saved_changes
    changes[:id].should eq({nil, record.id})
    changes[:name].should eq({nil, "Ada"})
    changes[:role].should eq({nil, "member"})
    changes.has_key?(:avatar).should be_false
    record.saved_change_to?(:name).should be_true
    record.changed?.should be_false
  end

  it "keeps what an update wrote, old and new, and answers the per-attribute questions" do
    record = person
    record.name = "Ada Lovelace"
    record.save!

    record.saved_changes.keys.sort!.should eq([:name, :updated_at])
    record.saved_change(:name).should eq({"Ada", "Ada Lovelace"})
    record.saved_change_to?(:age).should be_false
    record.saved_change(:age).should be_nil
    record.attribute_before_last_save(:name).should eq("Ada")
    record.attribute_before_last_save(:age).should eq(36)
  end

  it "is empty after a save that changed nothing, and cleared by reload! and clear_changes_information" do
    record = person
    record.save!
    record.saved_changes?.should be_false

    record.age = 40
    record.save!
    record.reload!
    record.saved_changes.should be_empty

    record.age = 41
    record.save!
    record.clear_changes_information
    record.saved_changes?.should be_false
    record.changed?.should be_false
  end

  it "is left as it was by a failed save and by a write in place" do
    record = person
    record.age = 40
    record.save!
    record.name = ""
    record.save.should be_false
    record.saved_change(:age).should eq({36, 40})

    record.name = "Ada"
    record.age = 41
    record.save!
    record.increment!(:age)
    record.saved_change(:age).should eq({40, 41})
  end

  it "is put back to the previous save's changes when the save is rolled back" do
    record = person
    record.age = 40
    record.save!

    SavedChangesDB.transaction do
      record.name = "Grace"
      record.save!
      record.saved_change_to?(:name).should be_true
      raise DB::Rollback.new
    end
    record.saved_change(:age).should eq({36, 40})
    record.saved_change_to?(:name).should be_false
  end

  it "is kept by update!, create! and the optimistic locking path, and by a struct model" do
    record = person
    record.age = 50
    record.update!
    record.saved_change(:age).should eq({36, 50})

    created = ScPerson.new
    created.name = "Grace"
    created.create!
    created.saved_change(:name).should eq({nil, "Grace"})
    created.changed?.should be_false

    locked = ScLocked.new
    locked.name = "v1"
    locked.save!
    locked.name = "v2"
    locked.save!
    locked.saved_change(:name).should eq({"v1", "v2"})

    note = ScNote.new
    note.body = "draft"
    note.save!
    note.body = "final"
    note.save!
    note.saved_change(:body).should eq({"draft", "final"})
    note.changed?.should be_false

    created_note = ScNote.new
    created_note.body = "new"
    created_note.create!
    created_note.changed?.should be_false
    created_note.saved_change(:body).should eq({nil, "new"})
  end

  it "is left as it was when an optimistic lock refuses the save, and copies byte slices it reports" do
    locked = ScLocked.new
    locked.name = "v1"
    locked.save!
    stale = ScLocked.find!(locked.id!)
    locked.name = "v2"
    locked.save!
    stale.name = "v3"
    expect_raises(CQL::OptimisticLockError) { stale.save! }
    stale.saved_changes?.should be_false

    record = person
    record.avatar = Bytes[1, 2]
    record.save!
    record.avatar.not_nil![0] = 9_u8
    record.saved_change(:avatar).should eq({nil, Bytes[1, 2]})
  end

  it "puts back the previous changes when a rolled-back save wrote nothing" do
    record = person
    record.age = 40
    record.save!
    SavedChangesDB.transaction do
      record.save!
      record.saved_changes?.should be_false
      raise DB::Rollback.new
    end
    record.saved_change(:age).should eq({36, 40})
  end

  it "answers what the next save writes, and the values as last loaded or saved" do
    record = person
    record.attribute_was(:age).should eq(36)
    record.age = 37
    record.will_save_change_to?(:age).should be_true
    record.will_save_change_to?(:name).should be_false
    record.attribute_change_to_be_saved(:age).should eq({36, 37})
    record.attribute_change_to_be_saved(:name).should be_nil
    record.attribute_in_database(:age).should eq(36)
    record.attribute_was(:age).should eq(36)
    record.changes_to_save.should eq(record.changes)
    record.has_changes_to_save?.should be_true
    ScPerson.new.attribute_was(:age).should be_nil
  end

  it "restores the values as last loaded or saved, all or the named ones, copying byte slices" do
    record = person
    record.avatar = Bytes[1, 2]
    record.save!
    record.name = "Grace"
    record.age = 99
    record.avatar.not_nil![0] = 9_u8

    record.restore_attributes(:age)
    {record.name, record.age}.should eq({"Grace", 36})
    record.restore_attributes
    {record.name, record.avatar}.should eq({"Ada", Bytes[1, 2]})
    record.changed?.should be_false
    record.avatar.not_nil![0] = 7_u8
    record.attribute_changed?(:avatar).should be_true
  end

  it "refuses an unknown attribute name, naming the attributes, and restoring a record never loaded or saved" do
    record = person
    error = expect_raises(ArgumentError, /ScPerson has no attribute :nmae\. Attributes: .*name/) { record.saved_change_to?(:nmae) }
    expect_raises(ArgumentError, /:nmae/) { record.will_save_change_to?(:nmae) }
    expect_raises(ArgumentError, /:nmae/) { record.attribute_was(:nmae) }
    expect_raises(ArgumentError, /:nmae/) { record.restore_attributes(:nmae) }
    error.message.to_s.should contain("age")
    expect_raises(ArgumentError, "ScPerson was never loaded or saved: it has no values to restore") do
      ScPerson.new.restore_attributes
    end
  end
end

describe "first_or_initialize, first_or_create and build with a block" do
  before_each { SavedChangesDB.sc_people.create! }
  after_each { SavedChangesDB.sc_people.drop! }

  it "first_or_initialize finds the first record, or builds one from the relation's conditions and the fields" do
    existing = person("Ada")
    ScPerson.where(name: "Ada").first_or_initialize.id.should eq(existing.id)

    built = ScPerson.where(role: "admin").first_or_initialize(name: "Grace")
    {built.persisted?, built.name, built.role}.should eq({false, "Grace", "admin"})
    ScPerson.first_or_initialize.id.should eq(existing.id)
  end

  it "first_or_create saves a new record with validations, and returns it unsaved when they fail" do
    created = ScPerson.where(role: "admin").first_or_create(name: "Grace")
    created.persisted?.should be_true
    ScPerson.find!(created.id!).role.should eq("admin")
    ScPerson.where(role: "admin").first_or_create(name: "Other").id.should eq(created.id)

    invalid = ScPerson.where(role: "guest").first_or_create
    invalid.persisted?.should be_false
    invalid.errors.map(&.field).should eq([:name])
    ScPerson.where(role: "guest").count.should eq(0)
  end

  it "first_or_create! raises for an invalid record, and the class forwards behave as the relation" do
    expect_raises(CQL::RecordInvalid) { ScPerson.where(role: "guest").first_or_create! }
    ScPerson.first_or_create!(name: "Ada").persisted?.should be_true
    ScPerson.first_or_create(name: "Other").name.should eq("Ada")
    ScPerson.count.should eq(1)
  end

  it "yields only a newly built record to the block, before it is saved" do
    yielded = [] of String
    created = ScPerson.where(role: "admin").first_or_create! do |record|
      yielded << record.role
      record.name = "From block"
    end
    yielded.should eq(["admin"])
    ScPerson.find!(created.id!).name.should eq("From block")

    found = ScPerson.where(role: "admin").first_or_create! { |record| yielded << "again"; record.name = "x" }
    found.id.should eq(created.id)
    found = ScPerson.where(role: "admin").first_or_initialize { |_| yielded << "again" }
    found.id.should eq(created.id)
    ScPerson.first_or_create { |_| yielded << "again" }.id.should eq(created.id)
    yielded.should eq(["admin"])

    ScPerson.where(role: "guest").first_or_initialize(&.age=(5)).age.should eq(5)
  end

  it "build with a block, on the relation and the class" do
    built = ScPerson.where(role: "admin").build(name: "Grace", &.age=(7))
    {built.name, built.role, built.age, built.persisted?}.should eq({"Grace", "admin", 7, false})

    ScPerson.build(&.name=("Class")).name.should eq("Class")
  end

  it "takes a block on a bound model, which saves through its binding" do
    SavedChangesDB.transaction do |tx|
      ScPerson.on(tx).build(&.age=(3)).age.should eq(3)
      created = ScPerson.on(tx).where(role: "admin").first_or_create!(&.name=("Bound"))
      ScPerson.on(tx).find!(created.id!).name.should eq("Bound")
    end
  end
end
