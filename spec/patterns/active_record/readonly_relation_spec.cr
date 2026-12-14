require "./spec_helper"
require "../../support/schemas/soft_deletable_schema"

class ReadonlySoftUser
  include CQL::ActiveRecord::Model(Int32)
  include CQL::ActiveRecord::SoftDeletable

  db_context schema: SoftDeletableDB, table: :users

  property name : String
  property email : String
  property age : Int32 = 0

  def initialize(@name, @email, @age = 0)
  end
end

ReadonlyDB = CQL::Schema.define(:readonly_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("readonly_relation.db")) do
  table :readonly_notes do
    primary :id, Int64
    text :body
  end
end

struct ReadonlyNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ReadonlyDB, table: :readonly_notes

  property body : String = ""

  def initialize(@body = "")
  end
end

private def readonly_user(name : String, age : Int32) : TestUser
  TestUser.create!(name: name, email: "#{name.downcase}@example.com", age: age, password: "password123", password_confirmation: "password123")
end

private def ages : Array(Int32)
  TestUser.order_by(name: :asc).map(&.age)
end

describe "readonly relations" do
  # TestUser destroys its posts when deleted, so their table must exist
  before_each do
    UserDB.users.create!
    UserDB.posts.create!
    readonly_user("Ada", 30)
    readonly_user("Bob", 40)
  end

  after_each do
    UserDB.posts.drop!
    UserDB.users.drop!
  end

  it "marks every record it reads" do
    relation = TestUser.where(name: "Ada").readonly
    relation.first!.readonly?.should be_true
    relation.to_a.all?(&.readonly?).should be_true
    TestUser.readonly.find!(TestUser.find_by!(name: "Bob").id!).readonly?.should be_true
    TestUser.readonly.order_by(name: :asc).last!.readonly?.should be_true
    TestUser.readonly.find_by!(name: "Ada").readonly?.should be_true
    seen = [] of Bool
    TestUser.readonly.find_each(batch_size: 1) { |user| seen << user.readonly? }
    seen.should eq([true, true])
  end

  it "keeps the mark through chain calls, unscope and only" do
    TestUser.readonly.where(age: 30).order_by(name: :asc).limit(5).first!.readonly?.should be_true
    TestUser.readonly.unscope(:where).first!.readonly?.should be_true
    TestUser.readonly.only(:order).first!.readonly?.should be_true
    TestUser.readonly.where.not(name: "Bob").first!.readonly?.should be_true
  end

  it "is lifted by readonly(false)" do
    TestUser.readonly.readonly(false).first!.readonly?.should be_false
  end

  it "leaves other reads writable" do
    TestUser.first!.readonly?.should be_false
    TestUser.where(name: "Ada").first!.readonly?.should be_false
  end

  it "refuses every write and leaves the row as it was" do
    user = TestUser.readonly.find_by!(name: "Ada")
    user.age = 31
    expect_raises(CQL::ReadOnlyRecord, "TestUser is read-only") { user.save }
    expect_raises(CQL::ReadOnlyRecord) { user.save! }
    expect_raises(CQL::ReadOnlyRecord) { user.update! }
    expect_raises(CQL::ReadOnlyRecord) { user.update!(age: 32) }
    expect_raises(CQL::ReadOnlyRecord) { user.touch }
    expect_raises(CQL::ReadOnlyRecord) { user.touch! }
    expect_raises(CQL::ReadOnlyRecord) { user.delete! }
    ages.should eq([30, 40])
    TestUser.count.should eq(2)
  end

  it "can be marked on one record and still reloaded" do
    user = TestUser.find_by!(name: "Bob").readonly!
    user.readonly?.should be_true
    expect_raises(CQL::ReadOnlyRecord) { user.delete! }
    user.reload!.name.should eq("Bob")
    TestUser.readonly.first!.readonly?.should be_true
  end

  it "is offered on the model class and the query" do
    TestUser.readonly.first!.readonly?.should be_true
    TestUser.query.query.readonly?.should be_false
    TestUser.readonly.query.readonly?.should be_true
    TestUser.readonly.query.clone.readonly?.should be_true
    TestUser.readonly.readonly?.should be_true
  end

  it "refuses class-level writes of a read-only record" do
    user = TestUser.readonly.find_by!(name: "Ada")
    user.age = 50
    expect_raises(CQL::ReadOnlyRecord, "cannot update it") { TestUser.update!(user) }
    expect_raises(CQL::ReadOnlyRecord) { TestUser.on(UserDB.binding).update!(user) }
    fresh = TestUser.new(name: "Cy", email: "cy@example.com", age: 1, password: "password123", password_confirmation: "password123").readonly!
    expect_raises(CQL::ReadOnlyRecord, "cannot create it") { TestUser.create!(fresh) }
    ages.should eq([30, 40])
  end

  it "keeps the mark out of mass assignment" do
    user = TestUser.readonly.first!
    user.attributes({:cql_readonly => false} of Symbol => DB::Any)
    user.readonly?.should be_true
  end

  it "refuses bulk writes through the relation" do
    expect_raises(CQL::ReadOnlyRecord, "relation is read-only: cannot update_all") { TestUser.readonly.update_all(age: 1) }
    expect_raises(CQL::ReadOnlyRecord, "cannot delete_all") { TestUser.readonly.delete_all }
    expect_raises(CQL::ReadOnlyRecord, "cannot delete_all") { Post.readonly.delete_all }
    ages.should eq([30, 40])
  end

  it "is kept by merge, or, and and none, from either side" do
    plain, marked = TestUser.where(name: "Ada"), TestUser.where(name: "Bob").readonly
    plain.or(marked).readonly?.should be_true
    marked.or(plain).readonly?.should be_true
    plain.and(marked).readonly?.should be_true
    plain.merge(marked).readonly?.should be_true
    TestUser.where(age: 30).merge(TestUser.readonly).first!.readonly?.should be_true
    marked.none.readonly?.should be_true
    plain.or(TestUser.where(age: 40)).readonly?.should be_false
  end

  it "refuses deleting a read-only record through a has_many collection" do
    owner = TestUser.find_by!(name: "Ada")
    post = owner.posts.create(title: "Hello", body: "World")
    expect_raises(CQL::ReadOnlyRecord) { owner.posts.delete(Post.readonly.find!(post.id!)) }
    Post.count.should eq(1)
  end

  it "does not mark records loaded by preload" do
    owner = TestUser.find_by!(name: "Ada")
    owner.posts.create(title: "Hello", body: "World")
    user = TestUser.readonly.preload(:posts).find_by!(name: "Ada")
    user.readonly?.should be_true
    user.posts.to_a.first.readonly?.should be_false
  end

  describe "with a struct model" do
    before_each do
      ReadonlyDB.readonly_notes.create!
      ReadonlyNote.new("hi").save!
    end

    after_each { ReadonlyDB.readonly_notes.drop! }

    it "marks the record and refuses its writes" do
      note = ReadonlyNote.readonly.first!
      note.readonly?.should be_true
      note.body = "changed"
      expect_raises(CQL::ReadOnlyRecord) { note.save }
      expect_raises(CQL::ReadOnlyRecord) { note.delete! }
      ReadonlyNote.first!.body.should eq("hi")
      ReadonlyNote.first!.readonly?.should be_false
    end
  end

  describe "with soft deletes" do
    before_each do
      SoftDeletableDB.users.drop! rescue nil
      SoftDeletableDB.users.create!
      ReadonlySoftUser.new("Ada", "ada@example.com").save!
    end

    after_each { SoftDeletableDB.users.drop! }

    it "refuses soft, forced and undone deletes" do
      user = ReadonlySoftUser.readonly.first!
      expect_raises(CQL::ReadOnlyRecord) { user.delete! }
      expect_raises(CQL::ReadOnlyRecord) { user.force_delete! }
      ReadonlySoftUser.with_deleted.count.should eq(1)
      ReadonlySoftUser.first!.delete!.should be_true
      gone = ReadonlySoftUser.with_deleted.readonly.first!
      expect_raises(CQL::ReadOnlyRecord) { gone.restore! }
      ReadonlySoftUser.count.should eq(0)
    end
  end
end
