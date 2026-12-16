require "./spec_helper"

# `normalizes`: a property's value is rewritten when it is assigned, before a record is validated or written, and in
# keyword writes and keyword finders, so a value is stored and searched in one spelling.

NormDB = CQL::Schema.define(:norm_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("norm.db")) do
  table :norm_users do
    primary :id, Int64, auto_increment: true
    text :email
    text :name, null: true
    text :nickname, null: true
    bigint :norm_team_id, null: true
  end

  table :norm_teams do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :norm_locked do
    primary :id, Int64, auto_increment: true
    text :code
    lock_version :version
  end
end

class NormTeam
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NormDB, table: :norm_teams

  property name : String = ""
  has_many :users, NormUser, foreign_key: :norm_team_id

  def initialize(@name : String = "")
  end
end

class NormUser
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NormDB, table: :norm_users

  property email : String = ""
  property name : String?
  property nickname : String?
  property norm_team_id : Int64?

  normalizes :email, with: ->(value : String) { value.strip.downcase }
  normalizes :name, with: ->(value : String) { value.strip }
  normalizes :nickname, with: ->(value : String?) { value.presence || "anonymous" }, apply_to_nil: true

  validate :email, presence: true

  def initialize(@email : String = "", @name : String? = nil)
  end
end

# Inherits the parent's normalizers, and replaces one.
class NormAdmin < NormUser
  normalizes :name, with: ->(value : String) { value.strip.upcase }
end

class NormLocked
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::OptimisticLocking
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: NormDB, table: :norm_locked

  property code : String = ""
  property version : Int32 = 1

  normalizes :code, with: ->(value : String) { value.strip.upcase }
  optimistic_locking version_column: :version

  def initialize(@code : String = "")
  end
end

struct NormValue
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NormDB, table: :norm_users

  property email : String = ""
  @[DB::Field(key: "name")]
  property display : String?

  normalizes :email, with: ->(value : String) { value.strip.downcase }
  normalizes :display, with: ->(value : String) { value.strip }

  def initialize(@email : String = "")
  end
end

describe "normalizes" do
  before_each do
    NormDB.norm_users.create!
    NormDB.norm_teams.create!
    NormDB.norm_locked.create!
  end

  after_each do
    NormDB.norm_locked.drop!
    NormDB.norm_teams.drop!
    NormDB.norm_users.drop!
  end

  it "normalizes a value when it is assigned" do
    user = NormUser.new
    user.email = "  Ada@Example.COM "
    user.email.should eq("ada@example.com")
    user.name = " Ada "
    user.name.should eq("Ada")
    user.name = nil
    user.name.should be_nil
  end

  it "normalizes values the constructor set before it validates and saves" do
    user = NormUser.new("  ADA@EXAMPLE.COM ", " Ada ")
    user.valid?.should be_true
    user.email.should eq("ada@example.com")

    other = NormUser.new(" LIN@EXAMPLE.COM ")
    other.save!
    NormUser.find!(other.id!).email.should eq("lin@example.com")
    NormUser.find!(other.id!).nickname.should eq("anonymous")
  end

  it "normalizes nil only when apply_to_nil is set" do
    user = NormUser.create!(email: "a@x", name: nil, nickname: nil)
    user.name.should be_nil
    user.nickname.should eq("anonymous")
  end

  it "normalizes keyword writes" do
    created = NormUser.create!(email: " A@X ", name: " Ada ")
    NormUser.find!(created.id!).email.should eq("a@x")
    NormUser.update!(created.id!, email: " B@X ")
    NormUser.find!(created.id!).email.should eq("b@x")
    NormUser.insert_all([{email: " C@X "}])
    NormUser.where(email: "c@x").count.should eq(1)
    NormUser.where(email: "b@x").update_all(name: "  Bea ")
    NormUser.find!(created.id!).name.should eq("Bea")
  end

  it "normalizes the values of keyword finders" do
    NormUser.create!(email: "ada@example.com")
    NormUser.create!(email: "lin@example.com")
    NormUser.where(email: " ADA@example.com").count.should eq(1)
    NormUser.where(email: [" ADA@example.com", "LIN@EXAMPLE.COM"]).count.should eq(2)
    NormUser.find_by(email: "Ada@Example.com ").should_not be_nil
    NormUser.find_by!(email: "Ada@Example.com ").email.should eq("ada@example.com")
    NormUser.exists?(email: " LIN@example.com").should be_true
    NormUser.where.not(email: " ADA@EXAMPLE.COM").count.should eq(1)
    NormUser.where(email: "x").rewhere(email: " LIN@EXAMPLE.COM").count.should eq(1)
    NormUser.delete_by!(email: " LIN@EXAMPLE.COM ").rows_affected.should eq(1)
    NormUser.count.should eq(1)
  end

  it "normalizes upserts and an association's finders" do
    team = NormTeam.new("core").tap(&.save!)
    user = NormUser.create!(email: "ada@x", norm_team_id: team.id)
    NormUser.upsert_all([{id: user.id!, email: " ADA@Y "}], on_conflict: :id)
    NormUser.find!(user.id!).email.should eq("ada@y")
    team.users.find(email: " ADA@Y ").size.should eq(1)
    team.users.find_by(email: "Ada@Y").should_not be_nil
  end

  it "answers the normalized value of an attribute" do
    NormUser.normalize_value_for(:email, "  A@B ").should eq("a@b")
    NormUser.normalize_value_for(:nickname, nil).should eq("anonymous")
    NormUser.normalize_value_for(:name, nil).should be_nil
    NormUser.normalize_value_for(:id, 7).should eq(7)
  end

  it "normalizes a record's stored value on request" do
    NormDB.exec("INSERT INTO norm_users (email) VALUES (' OLD@X ')")
    # Stored before normalization: a normalized finder no longer matches it
    NormUser.find_by(email: " OLD@X ").should be_nil
    legacy = NormUser.first!
    legacy.email.should eq(" OLD@X ")
    legacy.normalize_attribute(:email)
    legacy.email.should eq("old@x")
  end

  it "leaves a saved row's stored value alone until that attribute is assigned" do
    NormDB.exec("INSERT INTO norm_users (email, name) VALUES (' OLD@X ', 'a')")
    legacy = NormUser.first!
    legacy.valid?.should be_true
    legacy.email.should eq(" OLD@X ")
    legacy.name = "b"
    legacy.save!
    NormDB.query.from(:norm_users).select(:email).get(String).should eq(" OLD@X ")
  end

  it "keeps a saved row's stored value in memory through reload!, update! and restore_attributes" do
    NormDB.exec("INSERT INTO norm_users (email, name) VALUES (' OLD@X ', 'a')")
    legacy = NormUser.first!
    legacy.reload!
    legacy.email.should eq(" OLD@X ")
    legacy.update!
    legacy.email.should eq(" OLD@X ")

    NormDB.exec("INSERT INTO norm_locked (code, version) VALUES (' old ', 1)")
    locked = NormLocked.first!
    locked.reload!
    locked.code.should eq(" old ")
    locked.changed?.should be_false
    locked.update!
    locked.code.should eq(" old ")
    locked.code = " new "
    locked.restore_attributes
    locked.code.should eq(" old ")
    locked.changed?.should be_false
  end

  it "normalizes an attribute stored under another column key" do
    value = NormValue.new("v@x")
    value.save!
    value.update_column(:name, " Vi ")
    value.display.should eq("Vi")
    value.attributes({:name => " Vo "} of Symbol => DB::Any)
    value.display.should eq("Vo")
  end

  it "normalizes attributes, update_column and update_columns" do
    user = NormUser.create!(email: "a@x")
    user.attributes(email: " B@X ")
    user.email.should eq("b@x")
    user.attributes({:name => " Bea "} of Symbol => DB::Any)
    user.name.should eq("Bea")
    user.update_column(:email, " C@X ")
    user.update_columns(name: " Cy ", nickname: "")
    NormUser.find!(user.id!).email.should eq("c@x")
    NormUser.find!(user.id!).name.should eq("Cy")
    NormUser.find!(user.id!).nickname.should eq("anonymous")
  end

  it "normalizes a qualified key next to a normalized one, and an IN list of a nilable attribute" do
    NormUser.create!(email: "a@x", name: "Ada", nickname: "")
    NormUser.where(email: " A@X ", "norm_users.name": "Ada").count.should eq(1)
    NormUser.where(nickname: ["", "x"]).count.should eq(1)
  end

  it "normalizes a model with optimistic locking and dirty tracking" do
    record = NormLocked.new(" ab ")
    record.save!
    NormLocked.find!(record.id!).code.should eq("AB")
    record.code = " cd "
    record.save!
    NormLocked.find!(record.id!).code.should eq("CD")
    record.update!(code: " ef ")
    NormLocked.find!(record.id!).code.should eq("EF")
  end

  it "normalizes a struct model" do
    value = NormValue.new(" V@X ")
    value.save!
    value.email.should eq("v@x")
    NormValue.find!(value.id!).email.should eq("v@x")
  end

  it "lets a subclass inherit and replace normalizers" do
    admin = NormAdmin.new(" ROOT@X ", " root ")
    admin.save!
    admin.email.should eq("root@x")
    admin.name.should eq("ROOT")
    NormAdmin.normalize_value_for(:name, " x ").should eq("X")
    NormUser.normalize_value_for(:name, " x ").should eq("x")
  end

  it "refuses normalizes before the property it rewrites" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class EarlyNormalizer
        include CQL::ActiveRecord::Model(Int64)

        normalizes :email, with: ->(value : String) { value.strip }
        property email : String = ""
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL normalizes error in EarlyNormalizer: `email` has no setter yet")
  end

  it "refuses two normalizers for one attribute in a class" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class TwiceNormalized
        include CQL::ActiveRecord::Model(Int64)

        property email : String = ""
        normalizes :email, with: ->(value : String) { value.strip }
        normalizes :email, with: ->(value : String) { value.downcase }
      end
      CRYSTAL

    success.should be_false
    error.should contain("`email` is normalized twice")
  end
end
