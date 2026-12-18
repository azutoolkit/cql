require "./spec_helper"

CQL::ActiveRecord::SecurePassword.cost = Crypto::Bcrypt::COST_RANGE.begin

SecureAttributesDB = CQL::Schema.define(:secure_attributes_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("secure_attributes.db")) do
  table :sa_accounts do
    primary :id, Int64, auto_increment: true
    text :email
    text :password_digest
    text :recovery_password_digest, null: true
    text :api_token
    text :invite_code, null: true
    text :admin_code, null: true
  end

  table :sa_keys do
    primary :id, Int64, auto_increment: true
    text :password_digest, null: true
  end
end

class SaAccount
  include CQL::ActiveRecord::Model(Int64)
  include JSON::Serializable
  db_context schema: SecureAttributesDB, table: :sa_accounts

  property email : String = ""
  has_secure_password
  has_secure_password :recovery_password, validations: false
  has_secure_token :api_token
  has_secure_token :invite_code, length: 36

  validate :api_token, presence: true

  def initialize(@email : String = "")
  end
end

class SaAdmin < SaAccount
  has_secure_token :admin_code
end

struct SaKey
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: SecureAttributesDB, table: :sa_keys

  property password_digest : String? = nil
  has_secure_password validations: false

  def initialize
  end
end

private def account(password = "correct horse") : SaAccount
  SaAccount.new("ada@example.com").tap do |record|
    record.password = password
    record.save!
  end
end

describe "secure attributes" do
  before_each do
    SecureAttributesDB.sa_accounts.create!
    SecureAttributesDB.sa_keys.create!
  end

  after_each do
    SecureAttributesDB.sa_accounts.drop!
    SecureAttributesDB.sa_keys.drop!
  end

  describe "has_secure_password" do
    it "stores a bcrypt digest, never the password, and authenticates against it" do
      record = account
      digest = record.password_digest.not_nil!
      digest.should start_with("$2")
      digest.should_not contain("correct horse")

      loaded = SaAccount.find!(record.id!)
      loaded.password.should be_nil
      loaded.password_digest.should eq(digest)
      loaded.authenticate("correct horse").should be(loaded)
      loaded.authenticate_password("correct horse").should be(loaded)
      loaded.authenticate("wrong").should be_nil
      loaded.authenticate("").should be_nil
      loaded.authenticate("x" * 100).should be_nil
    end

    it "requires a password on create, but not on a later update" do
      record = SaAccount.new("ada@example.com")
      record.save.should be_false
      record.errors[:password].should eq(["password is required"])
      record.errors.added?(:password, :presence).should be_true

      saved = account
      reloaded = SaAccount.find!(saved.id!)
      reloaded.email = "lovelace@example.com"
      reloaded.save.should be_true
      SaAccount.find!(saved.id!).authenticate("correct horse").should_not be_nil
    end

    it "refuses a password over the bcrypt limit and keeps the old digest" do
      max = CQL::ActiveRecord::SecurePassword::MAX_BYTES
      record = account
      digest = record.password_digest
      record.password = "x" * (max + 1)
      record.save.should be_false
      record.errors[:password].should eq(["password is too long (maximum is #{max} bytes)"])
      record.password_digest.should eq(digest)

      fresh = SaAccount.new("b@example.com")
      fresh.password = "é" * (max // 2 + 1)
      fresh.save.should be_false
      fresh.errors[:password].should eq(["password is too long (maximum is #{max} bytes)"])

      fresh.password = "x" * max
      fresh.save.should be_true
      SaAccount.find!(fresh.id!).authenticate("x" * max).should_not be_nil
    end

    it "checks the confirmation only when one is given" do
      record = SaAccount.new("ada@example.com")
      record.password = "correct horse"
      record.password_confirmation = "correct horses"
      record.save.should be_false
      record.errors[:password_confirmation].should eq(["password_confirmation doesn't match password"])

      record.password_confirmation = "correct horse"
      record.save.should be_true
    end

    it "clears the digest for nil and ignores an empty string" do
      record = account
      digest = record.password_digest
      record.password = ""
      record.password_digest.should eq(digest)
      record.password = nil
      record.password_digest.should be_nil
      record.password.should be_nil
    end

    it "supports a named attribute, and raises for a long one when its validations are off" do
      record = account
      record.recovery_password = "spare key"
      record.save!
      loaded = SaAccount.find!(record.id!)
      loaded.authenticate_recovery_password("spare key").should be(loaded)
      loaded.authenticate_recovery_password("correct horse").should be_nil
      loaded.authenticate("spare key").should be_nil

      expect_raises(ArgumentError, "recovery_password is longer than #{CQL::ActiveRecord::SecurePassword::MAX_BYTES} bytes") do
        loaded.recovery_password = "x" * 73
      end
    end

    it "keeps the password out of inspect, JSON and the stored attributes" do
      record = SaAccount.new("ada@example.com")
      record.password = "correct horse"
      record.password_confirmation = "correct horse"
      record.inspect.should_not contain("correct horse")
      record.to_s.should_not contain("correct horse")
      record.attributes.has_key?(:password).should be_false
      record.attributes.has_key?(:password_confirmation).should be_false
    end

    it "works on a struct model without validations" do
      key = SaKey.new
      key.password = "s3cret"
      key.save!
      SaKey.find!(key.id!).authenticate("s3cret").should_not be_nil
      SaKey.find!(key.id!).authenticate("other").should be_nil
    end

    it "does not authenticate against a malformed digest" do
      record = account
      ["not a digest", "$2a$04$short", "$2a$xx$#{"a" * 53}", "$9z$04$#{"a" * 53}", ""].each do |digest|
        SaAccount.where(id: record.id!).update_all(password_digest: digest)
        SaAccount.find!(record.id!).authenticate("correct horse").should be_nil
      end
    end

    it "requires a password again once it was set to nil on a saved record" do
      record = account
      record.password = nil
      record.save.should be_false
      record.errors[:password].should eq(["password is required"])
      record.password = "new horse"
      record.save.should be_true
      SaAccount.find!(record.id!).authenticate("new horse").should_not be_nil
    end

    it "leaves the password and its digest out of JSON" do
      record = account
      json = record.to_json
      json.should contain("ada@example.com")
      json.should_not contain("password")
      json.should_not contain(record.password_digest.not_nil!)
    end

    it "refuses a bcrypt cost outside its range" do
      expect_raises(ArgumentError, "bcrypt cost must be in 4..31, got 3") { CQL::ActiveRecord::SecurePassword.cost = 3 }
      CQL::ActiveRecord::SecurePassword.cost.should eq(4)
    end
  end

  describe "has_secure_token" do
    it "gives each token a value on save, of the declared length and alphabet" do
      record = account
      api_token = record.api_token.not_nil!
      api_token.size.should eq(24)
      record.invite_code.not_nil!.size.should eq(36)
      api_token.each_char { |char| CQL::ActiveRecord::SecureToken::ALPHABET.should contain(char) }
      SaAccount.find!(record.id!).api_token.should eq(api_token)
      account.api_token.should_not eq(api_token)
    end

    it "sets the token before validation, keeps one that is given, and fills it on the instance create!" do
      given = SaAccount.new("ada@example.com")
      given.password = "correct horse"
      given.api_token = "my-own-token-that-is-kept"
      given.save!
      given.api_token.should eq("my-own-token-that-is-kept")

      created = SaAccount.new("b@example.com")
      created.password = "correct horse"
      created.create!
      created.api_token.not_nil!.size.should eq(24)
    end

    it "does not change the token on update, and regenerate writes a new one" do
      record = account
      before = record.api_token
      record.email = "new@example.com"
      record.save!
      record.api_token.should eq(before)

      token = record.regenerate_api_token
      token.should_not eq(before)
      record.api_token.should eq(token)
      SaAccount.find!(record.id!).api_token.should eq(token)
    end

    it "fills a nil or empty token on every insert path but insert_all" do
      empty = SaAccount.new("a@example.com")
      empty.password = "correct horse"
      empty.api_token = ""
      empty.save!
      empty.api_token.not_nil!.size.should eq(24)

      built = SaAccount.new("b@example.com")
      built.password = "correct horse"
      SaAccount.create!(built).api_token.not_nil!.size.should eq(24)
      SaAccount.find!(built.id!).api_token.should eq(built.api_token)

      direct = SaAccount.create!(email: "c@example.com", password_digest: "x")
      direct.api_token.not_nil!.size.should eq(24)
      direct.invite_code.not_nil!.size.should eq(36)
      SaAccount.create!(email: "d@example.com", password_digest: "x", api_token: "kept").api_token.should eq("kept")
      SaAccount.find_or_create_by(email: "e@example.com", password_digest: "x").api_token.not_nil!.size.should eq(24)
    end

    it "fills a subclass's own tokens and its parent's" do
      admin = SaAdmin.new("root@example.com")
      admin.password = "correct horse"
      admin.save!
      admin.api_token.not_nil!.size.should eq(24)
      admin.admin_code.not_nil!.size.should eq(24)
      plain = account
      plain.responds_to?(:admin_code).should be_false
    end

    it "keeps the old token when the regenerated one cannot be saved" do
      record = account
      before = record.api_token
      record.email = "x" * 3
      record.password = "x" * 73
      expect_raises(CQL::RecordInvalid) { record.regenerate_api_token }
      record.api_token.should eq(before)
    end

    it "refuses a length below 24" do
      expect_raises(ArgumentError, "at least 24") { CQL::ActiveRecord::SecureToken.generate(10) }
    end
  end
end
