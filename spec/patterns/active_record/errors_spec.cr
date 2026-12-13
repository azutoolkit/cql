require "./spec_helper"

ErrorsDB = CQL::Schema.define(:errors_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("errors_object.db")) do
  table :errors_accounts do
    primary :id, Int64, auto_increment: true
    text :name
    text :email
  end
end

# Adds an error from a validator, as `errors.add` would.
class ErrorsBannedNameValidator < CQL::ActiveRecord::Validations::CustomValidator
  def initialize(@record : ErrorsAccount)
  end

  def valid? : Array(CQL::ActiveRecord::Validations::Error)
    @record.errors.add(:name, "name is blocked", :blocked) if @record.name == "blocked"
    return [] of CQL::ActiveRecord::Validations::Error unless @record.name == "banned"
    [CQL::ActiveRecord::Validations::Error.new(:name, "name is banned")]
  end
end

class ErrorsAccount
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ErrorsDB, table: :errors_accounts

  property name : String = ""
  property email : String = ""
  property add_in : String = ""

  validate :name, presence: true
  validate :email, match: /@/
  use ErrorsBannedNameValidator

  before_validation :add_before
  after_validation :add_after
  before_save :add_before_save

  def initialize(@name = "", @email = "")
  end

  private def add_before
    errors.add(:email, "email is reserved", :reserved) if add_in == "before_validation"
  end

  private def add_after
    errors.add(:email, "email was rejected") if add_in == "after_validation"
  end

  private def add_before_save
    errors.add(:email, "too late") if add_in == "before_save"
  end
end

struct ErrorsValue
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ErrorsDB, table: :errors_accounts

  property name : String = ""
  property email : String = ""

  validate :name, presence: true
  before_validation :flag

  def initialize(@name = "", @email = "")
  end

  private def flag
    errors.add(:name, "name is flagged") if name == "flagged"
  end
end

private def error(field, message, type = nil)
  CQL::ActiveRecord::Validations::Error.new(field, message, type)
end

describe CQL::Errors do
  it "looks up, adds, deletes and reports errors by field" do
    errors = CQL::Errors.new
    errors.add(:email, "email must be present", :presence)
    errors.add(:email, "email is odd")
    errors << error(:name, "name is short", :size)

    errors[:email].should eq(["email must be present", "email is odd"])
    errors[:age].should be_empty
    errors.include?(:name).should be_true
    errors.include?(:age).should be_false
    errors.includes?(:name).should be_true
    errors.added?(:email, :presence).should be_true
    errors.added?(:email, :invalid).should be_true
    errors.added?(:email, "email is odd").should be_true
    errors.added?(:name, :presence).should be_false
    errors.details.should eq({:email => [{error: :presence}, {error: :invalid}], :name => [{error: :size}]})
    errors.attribute_names.should eq([:email, :name])
    errors.group_by_attribute[:email].size.should eq(2)
    errors.full_messages.should eq(errors.messages)
    errors.to_h.should eq({:email => ["email must be present", "email is odd"], :name => ["name is short"]})
    errors.to_json.should eq(%({"email":["email must be present","email is odd"],"name":["name is short"]}))

    errors.merge!(CQL::Errors.new([error(:age, "age is odd")]))[:age].should eq(["age is odd"])
    errors.delete(:age)
    errors.delete(:email).map(&.message).should eq(["email must be present", "email is odd"])
    errors.messages.should eq(["name is short"])
    errors.clear.empty?.should be_true
  end

  it "reads like the array it replaced" do
    errors = CQL::Errors.new([error(:name, "name must be present"), error(:email, "bad")])

    errors.size.should eq(2)
    errors.first.field.should eq(:name)
    errors[1].message.should eq("bad")
    errors.last.field.should eq(:email)
    (errors + [error(:age, "old")]).size.should eq(3)
    errors.hash.should eq(CQL::Errors.new([error(:name, "name must be present", :presence), error(:email, "bad")]).hash)
    errors.map(&.field).should eq([:name, :email])
    errors.should eq([error(:name, "name must be present", :presence), error(:email, "bad")])
    errors.to_a.should be_a(Array(CQL::ActiveRecord::Validations::Error))
  end
end

describe "a record's errors" do
  before_each { ErrorsDB.errors_accounts.create! }
  after_each { ErrorsDB.errors_accounts.drop! }

  it "keeps what the last validation found until the record is validated again" do
    account = ErrorsAccount.new("", "ada@example.com")
    account.valid?.should be_false
    account.invalid?.should be_true
    account.errors[:name].should eq(["name must be present"])
    account.errors.details[:name].should eq([{error: :presence}])

    account.name = "Ada"
    account.errors[:name].should eq(["name must be present"]) # not recomputed
    account.valid?.should be_true
    account.errors.empty?.should be_true
  end

  it "validates a record never validated when its errors are read" do
    ErrorsAccount.new("", "nope").errors.attribute_names.should eq([:name, :email])
  end

  it "runs the rules of a context given to errors" do
    account = ErrorsAccount.new("Ada", "ada@example.com")
    account.valid?.should be_true
    account.name = ""
    account.errors(:update)[:name].should eq(["name must be present"])
  end

  it "stops save and save! on an error a validation callback or a validator added" do
    {"before_validation" => "email is reserved", "after_validation" => "email was rejected"}.each do |hook, message|
      account = ErrorsAccount.new("Ada", "ada@example.com")
      account.add_in = hook
      account.save.should be_false
      account.errors[:email].should eq([message])
      account.persisted?.should be_false

      error = expect_raises(CQL::RecordInvalid) { account.save! }
      error.error_messages.should eq([message])
    end

    blocked = ErrorsAccount.new("blocked", "ada@example.com")
    blocked.save.should be_false
    blocked.errors.added?(:name, :blocked).should be_true

    banned = ErrorsAccount.new("banned", "ada@example.com")
    banned.save.should be_false
    banned.errors[:name].should eq(["name is banned"])
    ErrorsAccount.count.should eq(0)
  end

  it "keeps an error added in before_validation beside the rules' own" do
    account = ErrorsAccount.new("", "ada@example.com")
    account.add_in = "before_validation"
    account.save.should be_false
    account.errors.messages.should eq(["email is reserved", "name must be present"])
    account.errors.added?(:email, :reserved).should be_true
  end

  it "does not stop the save for an error added in before_save" do
    account = ErrorsAccount.new("Ada", "ada@example.com")
    account.add_in = "before_save"
    account.save.should be_true
    account.errors[:email].should eq(["too late"])
  end

  it "starts each save with no errors" do
    account = ErrorsAccount.new("", "ada@example.com")
    account.save.should be_false
    account.name = "Ada"
    account.save.should be_true
    account.errors.empty?.should be_true
  end

  it "gives a copy of a struct record errors of its own" do
    value = ErrorsValue.new("")
    value.valid?.should be_false
    copy = value
    copy.name = "Ada"
    copy.valid?.should be_true

    value.errors[:name].should eq(["name must be present"])
    copy.errors.empty?.should be_true
  end

  it "validates the instance create! as :create and keeps its errors" do
    account = ErrorsAccount.new("", "ada@example.com")
    error = expect_raises(CQL::RecordInvalid) { account.create! }
    error.error_fields.should eq([:name])
    account.errors[:name].should eq(["name must be present"])
  end

  it "stops a struct record's save on an error its callback added" do
    value = ErrorsValue.new("flagged")
    value.save.should be_false
    value.errors[:name].should eq(["name is flagged"])
    expect_raises(CQL::RecordInvalid, "name is flagged") { value.save! }

    value.name = "Ada"
    value.save.should be_true
    value.errors.empty?.should be_true
  end

  it "shares a struct record's errors with a copy until one is validated again" do
    value = ErrorsValue.new("")
    value.valid?.should be_false
    copy = value
    copy.errors.add(:email, "seen by both")
    value.errors[:email].should eq(["seen by both"])
  end

  it "keeps errors out of what is read back from the database" do
    account = ErrorsAccount.new("Ada", "ada@example.com")
    account.save.should be_true
    ErrorsAccount.find!(account.id!).errors.empty?.should be_true
  end
end
