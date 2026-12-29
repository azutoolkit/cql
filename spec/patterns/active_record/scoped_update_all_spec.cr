require "./spec_helper"

private def scoped_user(name : String, age : Int32) : TestUser
  TestUser.create!(name: name, email: "#{name.downcase}@example.com", age: age, password: "password123", password_confirmation: "password123")
end

# The users table without callbacks or associations, so `delete_all` deletes in bulk.
class ScopedPlainUser
  include CQL::ActiveRecord::Model(Int32)
  db_context schema: UserDB, table: :users

  property age : Int32 = 0
end

# Runs *change* once, right after the first SELECT the block sends: what another process does between a relation's read
# of its keys and its write.
private def after_first_select(change : Proc(Nil), &)
  pending = true
  name = "spec_after_first_select"
  CQL::Telemetry.subscribe(name) do |event|
    if pending && event.operation == :select
      pending = false
      change.call
    end
  end
  yield
ensure
  CQL::Telemetry.unsubscribe("spec_after_first_select")
end

describe "update_all on a relation" do
  before_each do
    UserDB.users.create!
    UserDB.posts.create!
  end

  after_each do
    UserDB.posts.drop!
    UserDB.users.drop!
  end

  it "updates only the rows the relation selects and returns how many" do
    scoped_user("Ada", 30)
    scoped_user("Bob", 40)
    scoped_user("Cy", 50)

    TestUser.where { age >= 40 }.update_all(name: "Old").should eq(2)

    TestUser.order_by(age: :asc).pluck(:name, as: String).should eq(["Ada", "Old", "Old"])
  end

  it "takes a hash of values" do
    scoped_user("Ada", 30)
    scoped_user("Bob", 40)

    TestUser.where(name: "Ada").update_all({:age => 31} of Symbol => DB::Any).should eq(1)
    TestUser.find_by!(name: "Ada").age.should eq(31)
  end

  it "honours limit, order and joins" do
    ada = scoped_user("Ada", 30)
    bob = scoped_user("Bob", 40)
    scoped_user("Cy", 50)
    Post.create!(title: "Ada", body: "b", user_id: ada.id!)
    Post.create!(title: "Bob", body: "b", user_id: bob.id!)

    TestUser.order_by(age: :desc).limit(1).update_all(name: "Oldest").should eq(1)
    TestUser.joins(:posts) { posts.title == "Bob" }.update_all(age: 41).should eq(1)

    TestUser.order_by(age: :asc).pluck(:name, :age, as: {String, Int32}).should eq([{"Ada", 30}, {"Bob", 41}, {"Oldest", 50}])
  end

  it "updates an association's rows only" do
    ada = scoped_user("Ada", 30)
    bob = scoped_user("Bob", 40)
    2.times { |i| ada.posts.create(title: "Ada #{i}", body: "b") }
    bob.posts.create(title: "Bob", body: "b")

    ada.posts.update_all(body: "edited").should eq(2)

    Post.where(body: "edited").count.should eq(2)
    bob.posts.query.pluck(:body, as: String).should eq(["b"])
  end

  it "returns 0 when nothing matches" do
    scoped_user("Ada", 30)

    TestUser.where(name: "nobody").update_all(age: 1).should eq(0)
    TestUser.none.update_all(age: 1).should eq(0)
  end

  it "refuses an empty set of values" do
    expect_raises(ArgumentError, "update_all needs at least one column") do
      TestUser.query.update_all({} of Symbol => DB::Any)
    end
  end

  it "updates every row from the model class" do
    scoped_user("Ada", 30)
    scoped_user("Bob", 40)

    TestUser.update_all(age: 1).should eq(2)
    TestUser.where(age: 1).count.should eq(2)
  end

  it "checks the columns even when no row is selected" do
    expect_raises(CQL::UnknownColumnError) { TestUser.where(name: "nobody").update_all({:agee => 1.as(DB::Any)}) } # keywords: checked when compiled
  end

  it "refuses to change the primary key" do
    scoped_user("Ada", 30)

    expect_raises(ArgumentError, "cannot change the primary key id") { TestUser.query.update_all(id: 5) }
  end

  it "leaves out a row that stopped matching after its key was read" do
    ada = scoped_user("Ada", 30)
    scoped_user("Bob", 30)
    leave = -> { UserDB.exec("UPDATE users SET age = 99 WHERE id = #{ada.id!}"); nil }

    after_first_select(leave) { TestUser.where(age: 30).order_by(name: :asc).limit(5).update_all(name: "Old").should eq(1) }
    TestUser.find!(ada.id!).name.should eq("Ada")
  end

  it "claims a row for one of two callers that read it" do
    ada = scoped_user("Ada", 30)
    claimed = 0_i64
    rival = -> { claimed = TestUser.where(age: 30).update_all(age: 31); nil }

    after_first_select(rival) { TestUser.where(age: 30).update_all(age: 31).should eq(0) }
    claimed.should eq(1)
    TestUser.find!(ada.id!).age.should eq(31)
  end

  it "does the same in delete_all and update_counters" do
    ada = scoped_user("Ada", 30)
    bob = scoped_user("Bob", 40)

    after_first_select(-> { UserDB.exec("UPDATE users SET age = 31 WHERE id = #{ada.id!}"); nil }) do
      ScopedPlainUser.where(age: 30).delete_all.should eq(0)
    end
    after_first_select(-> { UserDB.exec("UPDATE users SET age = 41 WHERE id = #{bob.id!}"); nil }) do
      TestUser.where(age: 40).update_counters(age: 10).should eq(0)
    end
    TestUser.order_by(age: :asc).pluck(:age, as: Int32).should eq([31, 41])
  end

  it "still writes rows selected by raw SQL or a long list" do
    ids = Array.new(3) { |index| scoped_user("User#{index}", 20 + index).id! }

    TestUser.where("age > ?", 20).update_all(name: "raw").should eq(2)
    many = ids + (1_000_000..1_000_000 + CQL::Adapter::SQLite.dialect.max_bind_params // 2).map { |value| ids.first.class.new(value) }
    TestUser.where(id: many).update_all(name: "list").should eq(3)
  end
end
