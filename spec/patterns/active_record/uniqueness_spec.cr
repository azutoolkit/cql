require "./spec_helper"

UniqDB = CQL::Schema.define(:uniq_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("uniqueness.db")) do
  table :uniq_users do
    primary :id, Int64, auto_increment: true
    text :email
    text :username
    text :slug
    bigint :account_id
    text :nickname, null: true
    text :code
    text :handle, null: true, unique: true
    index [:email], unique: true
    index [:slug, :account_id], unique: true
    index [:username], unique: true
    index ["lower(username)"], unique: true, name: "idx_uniq_users_lower_username"
  end

  table :uniq_others do
    primary :id, Int64, auto_increment: true
    text :email
    index [:email], unique: true
  end
end

class UniqOther
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: UniqDB, table: :uniq_others

  property email : String = ""

  def initialize(@email = "")
  end
end

class UniqUser
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: UniqDB, table: :uniq_users

  property email : String = ""
  property username : String = ""
  property slug : String = ""
  property account_id : Int64 = 1
  property nickname : String?
  property code : String = ""
  property handle : String?
  @[DB::Field(ignore: true)]
  property echo : String? = nil
  @[DB::Field(ignore: true)]
  property racer : String? = nil

  validate :email, uniqueness: true
  validate :username, uniqueness: {case_sensitive: false}, message: "that name is in use"
  validate :slug, uniqueness: {scope: [:account_id, :slug]}
  validate :nickname, uniqueness: true
  validate :code, uniqueness: true, allow_blank: true

  before_save :race
  after_save :copy_elsewhere

  def initialize(@email = "", @username = "", @slug = "", @account_id = 1_i64)
  end

  # Writes another table, whose unique index can refuse it: not this record's duplicate.
  private def copy_elsewhere
    echo.try { |value| UniqOther.create!(UniqOther.new(value)) }
    true
  end

  # Another writer inserts the same value between the check and this write.
  private def race
    if value = racer
      UniqUser.create!(UniqUser.new(value, "racer-#{value}", "racer-#{value}", 99_i64).tap(&.code=("racer-#{value}")))
    end
    true
  end
end

describe "validate uniqueness:" do
  before_each do
    UniqDB.uniq_users.create!
    UniqDB.uniq_others.create!
  end

  after_each do
    UniqDB.uniq_users.drop!
    UniqDB.uniq_others.drop!
  end

  it "refuses a value another row has, and lets the record itself keep its own" do
    first = UniqUser.new("a@x.io", "ada", "post")
    first.save.should be_true
    first.valid?.should be_true

    second = UniqUser.new("a@x.io", "bob", "other")
    second.save.should be_false
    second.errors[:email].should eq(["email has already been taken"])
    second.errors.added?(:email, :taken).should be_true
    expect_raises(CQL::ActiveRecord::Validations::ValidationError) { second.save! }
  end

  it "compares case-insensitively with case_sensitive: false, with its own message" do
    UniqUser.new("a@x.io", "Ada", "one").save.should be_true
    other = UniqUser.new("b@x.io", "ADA", "two")
    other.valid?.should be_false
    other.errors[:username].should eq(["that name is in use"])
  end

  it "checks within scope:" do
    UniqUser.new("a@x.io", "ada", "post", 1_i64).save.should be_true
    UniqUser.new("b@x.io", "bob", "post", 2_i64).save.should be_true
    same = UniqUser.new("c@x.io", "cy", "post", 1_i64)
    same.valid?.should be_false
    same.errors[:slug].should eq(["slug has already been taken"])
  end

  it "does not check a nil value, nor a blank one under allow_blank:" do
    UniqUser.new("a@x.io", "ada", "one").save.should be_true
    UniqUser.new("b@x.io", "bob", "two").valid?.should be_true

    coded = UniqUser.new("c@x.io", "cy", "three").tap(&.code=("X1"))
    coded.save.should be_true
    UniqUser.new("d@x.io", "di", "four").tap(&.code=("X1")).valid?.should be_false
  end

  it "turns the unique index's refusal into the rule's error when two writers pass the check" do
    user = UniqUser.new("race@x.io", "ada", "post")
    user.racer = "race@x.io"
    user.save.should be_false
    user.errors[:email].should eq(["email has already been taken"])
    user.new_record?.should be_true
    UniqUser.count.should eq(1)

    again = UniqUser.new("race2@x.io", "bob", "post2")
    again.racer = "race2@x.io"
    expect_raises(CQL::ActiveRecord::Validations::ValidationError) { again.save! }

    saved = UniqUser.new("mine@x.io", "cy", "post3")
    saved.save.should be_true
    saved.email = "race3@x.io"
    saved.racer = "race3@x.io"
    saved.save.should be_false
    saved.errors[:email].should eq(["email has already been taken"])
    UniqUser.find!(saved.id!).email.should eq("mine@x.io")
  end

  it "raises a unique violation of another table that a callback wrote" do
    UniqOther.create!(UniqOther.new("dup@x.io"))
    user = UniqUser.new("dup@x.io", "ada", "post")
    user.echo = "dup@x.io"
    expect_raises(CQL::RecordNotUnique) { user.save }
    UniqUser.count.should eq(0)
  end
end

describe "CQL::ActiveRecord::Validations.violated_columns" do
  table = UniqDB.tables[:uniq_users]
  violation = ->(name : String, on : String?) do
    CQL::ConstraintError.build(:unique, Exception.new("duplicate"), constraint: name, table: on).as(CQL::RecordNotUnique)
  end

  it "maps a declared index or constraint name to its columns" do
    CQL::ActiveRecord::Validations.violated_columns(violation.call("idx_uniq_users_email", "uniq_users"), table, "uniq_users").should eq(["email"])
    CQL::ActiveRecord::Validations.violated_columns(violation.call("idx_uniq_users_slug_account_id", "public.uniq_users"), table, "uniq_users").should eq(["account_id", "slug"])
    CQL::ActiveRecord::Validations.violated_columns(violation.call("uniq_users_handle_key", nil), table, "uniq_users").should eq(["handle"])
  end

  it "answers nil for another table, an unknown name or an index on an expression" do
    CQL::ActiveRecord::Validations.violated_columns(violation.call("idx_uniq_users_email", "uniq_others"), table, "uniq_users").should be_nil
    CQL::ActiveRecord::Validations.violated_columns(violation.call("something_else", "uniq_users"), table, "uniq_users").should be_nil
    CQL::ActiveRecord::Validations.violated_columns(violation.call("idx_uniq_users_lower_username", "uniq_users"), table, "uniq_users").should be_nil
  end
end

describe "uniqueness: at compile time" do
  it "refuses options it does not take" do
    {
      %(validate :name, uniqueness: "yes")                => "`uniqueness:` for `:name` must be true or {scope: ..., case_sensitive: ...}",
      %(validate :name, uniqueness: {scope: "x"})         => "`uniqueness:` `scope:` for `:name` must be a symbol or an array of symbols",
      %(validate :name, uniqueness: {case_sensitive: 1})  => "`uniqueness:` `case_sensitive:` for `:name` must be true or false",
      %(validate :name, uniqueness: {where: :x})          => "`uniqueness:` for `:name` takes scope: and case_sensitive:, not `where:`",
      %(validate :name, uniqueness: {scope: :missing_id}) => "`scope: :missing_id` for `:name` names no attribute",
    }.each do |line, message|
      source = <<-CRYSTAL
        require "./src/cql"
        require "sqlite3"

        SnipDB = CQL::Schema.define(:snippet, adapter: CQL::Adapter::SQLite, uri: "sqlite3://%3Amemory%3A") do
          table :snippets do
            primary :id, Int64
            column :name, String
          end
        end

        class Snippet
          include CQL::ActiveRecord::Model(Int64)
          db_context SnipDB, :snippets
          property name : String = ""
          #{line}
          def initialize; end
        end

        Snippet.new.valid?
        CRYSTAL
      success, _, error = Snippets.compile(source)
      success.should be_false
      error.should contain(message)
    end
  end
end
