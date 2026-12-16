require "./spec_helper"

# Signed ids: `record.signed_id` makes a token that `Model.find_signed` turns back into the record, refusing a token
# that was changed, signed with another secret, made for another table or purpose, or expired.

SignedDB = CQL::Schema.define(:signed_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("signed.db")) do
  table :signed_users do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :signed_teams do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :signed_groups do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :signed_codes do
    primary :id, String, auto_increment: false
    text :name
  end

  table :signed_passes do
    primary :id, String, auto_increment: false
    text :name
  end
end

class SignedUser
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: SignedDB, table: :signed_users

  property name : String = ""

  def initialize(@name : String = "")
  end
end

class SignedTeam
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: SignedDB, table: :signed_teams

  property name : String = ""

  def initialize(@name : String = "")
  end

  def self.signed_id_secret : String?
    "a-team-secret-of-more-than-thirty-two-bytes"
  end
end

# Another table on the shared secret.
class SignedGroup
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: SignedDB, table: :signed_groups

  property name : String = ""

  def initialize(@name : String = "")
  end
end

class SignedCode
  include CQL::ActiveRecord::Model(String)
  db_context schema: SignedDB, table: :signed_codes

  property name : String = ""

  def initialize(@name : String = "")
  end
end

class SignedPass
  include CQL::ActiveRecord::Model(UUID)
  db_context schema: SignedDB, table: :signed_passes

  property name : String = ""

  def initialize(@name : String = "")
  end
end

SIGNED_SECRET = "spec-signed-id-secret-0123456789abcdef"

describe "signed ids" do
  before_each do
    CQL.config.signed_id_secret = SIGNED_SECRET
    SignedDB.signed_users.create!
    SignedDB.signed_teams.create!
    SignedDB.signed_passes.create!
    SignedDB.signed_groups.create!
    SignedDB.signed_codes.create!
  end

  after_each do
    SignedDB.signed_codes.drop!
    SignedDB.signed_groups.drop!
    SignedDB.signed_passes.drop!
    SignedDB.signed_teams.drop!
    SignedDB.signed_users.drop!
    CQL.config.signed_id_secret = nil
  end

  it "finds the record a token names" do
    user = SignedUser.new("ada").tap(&.save!)
    token = user.signed_id
    token.count('.').should eq(1)
    SignedUser.find_signed(token).try(&.name).should eq("ada")
    SignedUser.find_signed!(token).id.should eq(user.id)
  end

  it "refuses a changed token, another secret, another table and another purpose" do
    user = SignedUser.new("ada").tap(&.save!)
    other = SignedUser.new("lin").tap(&.save!)
    token = user.signed_id(purpose: "reset")

    payload, signature = token.split('.')
    forged = Base64.urlsafe_encode(String.new(Base64.decode(payload)).sub(%("id":#{user.id}), %("id":#{other.id})), padding: false)
    SignedUser.find_signed("#{forged}.#{signature}", purpose: "reset").should be_nil
    SignedUser.find_signed(token[0...-1], purpose: "reset").should be_nil
    SignedUser.find_signed("not a token", purpose: "reset").should be_nil
    SignedUser.find_signed("a.b.c", purpose: "reset").should be_nil

    SignedUser.find_signed(token).should be_nil
    SignedUser.find_signed(token, purpose: "invite").should be_nil
    SignedUser.find_signed(token, purpose: "reset").should_not be_nil

    SignedTeam.find_signed(token, purpose: "reset").should be_nil
    team = SignedTeam.new("core").tap(&.save!)
    SignedUser.find_signed(team.signed_id).should be_nil
    SignedTeam.find_signed(team.signed_id).try(&.name).should eq("core")

    CQL.config.signed_id_secret = SIGNED_SECRET.reverse
    SignedUser.find_signed(token, purpose: "reset").should be_nil
  end

  it "refuses a token of another table signed with the same secret, and does not show the table" do
    user = SignedUser.new("ada").tap(&.save!)
    group = SignedGroup.new("ops").tap(&.save!)
    user.id.should eq(group.id)
    SignedGroup.find_signed(user.signed_id).should be_nil
    SignedUser.find_signed(group.signed_id).should be_nil
    SignedGroup.find_signed(group.signed_id).try(&.name).should eq("ops")
    String.new(Base64.decode(user.signed_id.split('.').first)).should_not contain("signed_users")
  end

  it "refuses an over-long token and both expiry options together" do
    user = SignedUser.new("ada").tap(&.save!)
    long_purpose = "p" * 4000
    SignedUser.find_signed(user.signed_id(purpose: long_purpose), purpose: long_purpose).should be_nil
    SignedUser.find_signed(user.signed_id(purpose: "p" * 100), purpose: "p" * 100).should_not be_nil
    SignedUser.find_signed("a|b.c", purpose: "p").should be_nil
    expect_raises(ArgumentError, "not both") { user.signed_id(expires_in: 1.hour, expires_at: Time.utc) }
  end

  it "signs a String key" do
    code = SignedCode.new("promo").tap(&.save!)
    code.id.should_not be_nil
    SignedCode.find_signed(code.signed_id).try(&.name).should eq("promo")
  end

  it "refuses an expired token" do
    user = SignedUser.new("ada").tap(&.save!)
    SignedUser.find_signed(user.signed_id(expires_at: Time.utc - 1.second)).should be_nil
    SignedUser.find_signed(user.signed_id(expires_in: -1.second)).should be_nil
    SignedUser.find_signed(user.signed_id(expires_in: 1.hour)).should_not be_nil
  end

  it "raises from find_signed! for a refused token and for a deleted record" do
    user = SignedUser.new("ada").tap(&.save!)
    token = user.signed_id
    expect_raises(CQL::InvalidSignature, "SignedUser: the signed id is invalid") do
      SignedUser.find_signed!(token, purpose: "other")
    end
    user.delete!
    SignedUser.find_signed(token).should be_nil
    expect_raises(DB::NoResultsError) { SignedUser.find_signed!(token) }
  end

  it "verifies many tokens whatever characters their signatures hold" do
    users = (1..40).map { |index| SignedUser.new("u#{index}").tap(&.save!) }
    users.all? { |user| SignedUser.find_signed(user.signed_id(purpose: "p#{user.id}"), purpose: "p#{user.id}").try(&.id) == user.id }.should be_true
  end

  it "signs a UUID key" do
    pass = SignedPass.new("vip").tap(&.save!)
    SignedPass.find_signed(pass.signed_id).try(&.id).should eq(pass.id)
  end

  it "needs a saved record and a long enough secret" do
    expect_raises(CQL::Error, "needs a saved record") { SignedUser.new.signed_id }
    user = SignedUser.new("ada").tap(&.save!)
    CQL.config.signed_id_secret = "short"
    expect_raises(CQL::Error, "need a secret of at least 32 bytes") { user.signed_id }
    expect_raises(CQL::Error, "need a secret of at least 32 bytes") { SignedUser.find_signed("x.y") }
    CQL.config.signed_id_secret = nil
    expect_raises(CQL::Error, "CQL.config.signed_id_secret") { user.signed_id }
  end
end
