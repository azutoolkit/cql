require "./spec_helper"

# A model subclass keeps its own callbacks, validations, validators and dependent associations: the
# parent never runs what a subclass declares, and a subclass runs the parent's first, then its own.

class InheritanceStaff < InheritancePerson
  before_save :log_staff
  after_destroy :log_staff_destroyed
  validate :name, size: 3..20, message: "name must be 3 to 20 characters"
  use InheritanceNameValidator
  has_many :notes, InheritanceNote, foreign_key: :person_id, dependent: :delete_all
  # Declared again by the subclass below: it must still run once.
  before_save :log_staff

  private def log_staff
    InheritanceLog.calls << "staff"
  end

  private def log_staff_destroyed
    InheritanceLog.calls << "staff destroyed"
  end
end

class InheritanceManager < InheritanceStaff
  before_save :log_manager
  before_save :log_staff
  has_many :held_notes, InheritanceNote, foreign_key: :person_id, dependent: :restrict_with_error

  private def log_manager
    InheritanceLog.calls << "manager"
  end
end

# Reopened after its subclasses: they still run what it declares now, before their own.
class InheritancePerson
  after_save :log_person_saved

  private def log_person_saved
    InheritanceLog.calls << "person saved"
  end
end

# A subclass private to this file, of a parent defined in another file.
private class InheritanceTemp < InheritancePerson
  validate :name, size: 3..5, message: "temps have 3 to 5 letters"
end

# A subclass whose namespace has a namesake inside the parent's namespace.
module InheritanceBlog
  class Entry
    include CQL::ActiveRecord::Model(Int64)
    db_context InheritanceDB, :inheritance_people

    property name : String = ""
    validate :name, presence: true

    def initialize(@name : String = "")
    end
  end

  module InheritanceAdmin
  end
end

module InheritanceAdmin
  class Entry < InheritanceBlog::Entry
    validate :name, size: 3..5, message: "admin entries have 3 to 5 letters"
  end
end

describe "model subclasses" do
  before_each do
    InheritanceDB.inheritance_people.create!
    InheritanceDB.inheritance_notes.create!
    InheritanceLog.calls.clear
  end

  after_each do
    InheritanceDB.inheritance_notes.drop!
    InheritanceDB.inheritance_people.drop!
  end

  it "runs only the parent's callbacks when the parent is saved" do
    InheritancePerson.new("Al").save!
    InheritanceLog.calls.should eq(["person", "person saved"])
  end

  it "runs the parent's callbacks, then each subclass's own, in declaration order" do
    InheritanceStaff.new("Bea").save!
    InheritanceLog.calls.should eq(["person", "staff", "person saved"])

    InheritanceLog.calls.clear
    InheritanceManager.new("Cyd").save!
    InheritanceLog.calls.should eq(["person", "staff", "manager", "person saved"])
  end

  it "dispatches on the record's class when it is held as the parent type" do
    records = [InheritancePerson.new("Al"), InheritanceStaff.new("Bea")] of InheritancePerson
    records.each(&.save!)
    InheritanceLog.calls.should eq(["person", "person saved", "person", "staff", "person saved"])
  end

  it "keeps a subclass's validations off the parent" do
    InheritancePerson.new("Al").valid?.should be_true
    InheritancePerson.new("forbidden").valid?.should be_true
  end

  it "applies the parent's validations and the subclass's own to the subclass" do
    InheritanceStaff.new("").errors.map(&.message).should contain("name must be present")
    InheritanceStaff.new("Al").errors.map(&.message).should eq(["name must be 3 to 20 characters"])
    InheritanceStaff.new("forbidden").errors.map(&.message).should eq(["name is forbidden for staff"])
    InheritanceManager.new("Al").valid?.should be_false
    InheritanceManager.new("Cyd").valid?.should be_true
  end

  it "validates on the record's class when it is held as the parent type" do
    records = [InheritancePerson.new("Al"), InheritanceStaff.new("Al")] of InheritancePerson
    records.map(&.valid?).should eq([true, false])
  end

  it "applies the parent's validators to the subclass" do
    InheritancePerson.new("root").errors.map(&.message).should eq(["name is reserved"])
    InheritanceStaff.new("root").errors.map(&.message).should eq(["name is reserved"])
  end

  it "validates a private subclass of a model defined in another file" do
    InheritanceTemp.new("Al").errors.map(&.message).should eq(["temps have 3 to 5 letters"])
    InheritanceTemp.new("").errors.map(&.message).should contain("name must be present")
    InheritanceTemp.new("Bea").valid?.should be_true
  end

  it "validates a subclass whose namespace the parent's namespace shadows" do
    InheritanceAdmin::Entry.new("Al").errors.map(&.message).should eq(["admin entries have 3 to 5 letters"])
    InheritanceBlog::Entry.new("Al").valid?.should be_true
  end

  it "keeps a hook of the model's own beside CQL's" do
    InheritanceStaff::INHERITED_HOOK_RAN.should be_true
    InheritanceStaff.new("Al").valid?.should be_false
  end

  it "checks a subclass's restrict_with_error associations before deleting" do
    manager = InheritanceManager.new("Cyd")
    manager.save!
    InheritanceNote.new(manager.id, "held").save!

    expect_raises(CQL::ActiveRecord::Relations::BaseRelation::RelationError) { manager.delete! }
    InheritanceNote.count.should eq(1)
  end

  it "still refuses a rule on a name no model class defines" do
    source = <<-CRYSTAL
      require "./src/cql"
      require "sqlite3"

      SnipDB = CQL::Schema.define(:snippet, adapter: CQL::Adapter::SQLite, uri: "sqlite3://%3Amemory%3A") do
        table :people do
          primary :id, Int64
          column :name, String
        end
      end

      class SnipPerson
        include CQL::ActiveRecord::Model(Int64)
        db_context SnipDB, :people
        property name : String = ""
        validate :to_s, presence: true
        def initialize; end
      end

      SnipPerson.new.valid?
      CRYSTAL
    success, _, error = Snippets.compile(source)
    success.should be_false
    error.should contain("unknown attribute `:to_s`")
  end

  it "applies a subclass's dependent associations only to the subclass" do
    person = InheritancePerson.new("Al")
    person.save!
    staff = InheritanceStaff.new("Bea")
    staff.save!
    InheritanceNote.new(person.id, "kept").save!
    InheritanceNote.new(staff.id, "removed").save!

    InheritancePerson.delete_applies_dependents?.should be_false
    InheritanceStaff.delete_applies_dependents?.should be_true

    person.delete!
    staff.delete!
    InheritanceNote.all.map(&.body).should eq(["kept"])
  end

  it "keeps a subclass's destroy callbacks off the parent" do
    InheritancePerson.destroy_callbacks?.should be_true
    person = InheritancePerson.new("Al")
    person.save!
    staff = InheritanceStaff.new("Bea")
    staff.save!
    InheritanceLog.calls.clear

    person.delete!
    staff.delete!
    InheritanceLog.calls.should eq(["person destroyed", "person destroyed", "staff destroyed"])
  end

  it "runs a subclass's destroy callbacks on a bulk delete through its own query" do
    InheritanceStaff.new("Bea").save!
    InheritanceLog.calls.clear

    InheritanceStaff.where(name: "Bea").delete_all
    InheritanceLog.calls.should eq(["person destroyed", "staff destroyed"])
  end
end
