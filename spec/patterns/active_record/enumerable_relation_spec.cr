require "./spec_helper"

private def enum_user(name : String, age : Int32) : TestUser
  TestUser.create!(name: name, email: "#{name.downcase}@example.com", age: age, password: "password123", password_confirmation: "password123")
end

private def three_users
  enum_user("Ada", 30)
  enum_user("Bob", 40)
  enum_user("Cy", 50)
end

describe "a relation as an Enumerable" do
  # TestUser destroys its posts when deleted, so their table must exist
  before_each do
    UserDB.users.create!
    UserDB.posts.create!
  end

  after_each do
    UserDB.posts.drop!
    UserDB.users.drop!
  end

  it "iterates with Enumerable methods" do
    three_users

    TestUser.order_by(age: :asc).map(&.name).should eq(["Ada", "Bob", "Cy"])
    TestUser.where { age > 35 }.select(&.name.to_s.starts_with?("B")).map(&.name).should eq(["Bob"])
    TestUser.query.sum(&.age).should eq(120)
    TestUser.query.group_by(&.age.>(35)).transform_values(&.size).should eq({false => 1, true => 2})
    TestUser.order_by(age: :asc).map_with_index { |user, i| "#{i}:#{user.name}" }.should eq(["0:Ada", "1:Bob", "2:Cy"])
    TestUser.query.count(&.age.>(35)).should eq(2)
    TestUser.query.tally_by(&.age.>(35)).should eq({false => 1, true => 2})
  end

  it "reads the rows once, then answers from them" do
    three_users
    users = TestUser.order_by(age: :asc)
    users.loaded?.should be_false

    count_queries { users.map(&.name) }.size.should eq(1)
    users.loaded?.should be_true
    count_queries do
      users.to_a.size.should eq(3)
      users.size.should eq(3)
      users.empty?.should be_false
      users.any?.should be_true
      users.many?.should be_true
      users.first(2).map(&.name).should eq(["Ada", "Bob"])
      users.first?.try(&.name).should eq("Ada")
      users.find { |user| user.age == 40 }.try(&.name).should eq("Bob")
    end.should be_empty
  end

  it "keeps the SQL meaning without a block" do
    three_users
    users = TestUser.query.load

    count_queries { users.count.should eq(3) }.size.should eq(1)
    users.sum(:age).should eq(120)
    users.select(:name).should be_a(CQL::ActiveRecord::Queryable::PartialBuilder(TestUser, TestUser::Row))
    users.pluck(:name, as: String).sort.should eq(["Ada", "Bob", "Cy"])
    users.find(TestUser.find_by!(name: "Bob").id).try(&.name).should eq("Bob")
  end

  it "builds a new, unloaded relation from each chain call" do
    three_users
    users = TestUser.query.load

    narrowed = users.where { age > 35 }
    narrowed.loaded?.should be_false
    narrowed.compact_map(&.name).sort!.should eq(["Bob", "Cy"])
    users.size.should eq(3)
  end

  it "reloads after the table changes" do
    three_users
    users = TestUser.query.load
    enum_user("Dee", 60)

    users.size.should eq(3)
    users.reload.size.should eq(4)
  end

  it "answers size, empty?, first(n) and includes? with queries until loaded" do
    three_users
    bob = TestUser.find_by!(name: "Bob")
    users = TestUser.where { age > 35 }

    count_queries { users.size.should eq(2) }.first.should contain("COUNT(")
    count_queries { users.includes?(bob).should be_true }.size.should eq(1)
    users.includes?(TestUser.find_by!(name: "Ada")).should be_false
    count_queries { users.order_by(age: :asc).first(1).map(&.name).should eq(["Bob"]) }.first.should contain("LIMIT")
    users.loaded?.should be_false
  end

  it "answers includes? through the relation's limit and offset, by primary key" do
    three_users
    ada, cy = TestUser.find_by!(name: "Ada"), TestUser.find_by!(name: "Cy")

    TestUser.order_by(age: :asc).limit(2).includes?(cy).should be_false
    TestUser.order_by(age: :asc).offset(2).includes?(cy).should be_true
    TestUser.order_by(age: :asc).offset(1).includes?(ada).should be_false

    loaded = TestUser.query.load
    ada.name = "Changed"
    loaded.includes?(ada).should be_true
  end

  it "drops the loaded rows after delete_all and update_all" do
    three_users
    users = TestUser.where { age > 35 }.load

    users.update_all(age: 99).should eq(2)
    users.loaded?.should be_false
    users.map(&.age).should eq([99, 99])
    users.delete_all.should eq(2)
    users.loaded?.should be_false
    users.empty?.should be_true
  end

  it "keeps the relation's own smaller limit in first(n)" do
    three_users

    TestUser.order_by(age: :asc).limit(1).first(5).map(&.name).should eq(["Ada"])
    TestUser.order_by(age: :asc).limit(-1).first(2).map(&.name).should eq(["Ada", "Bob"])
    expect_raises(ArgumentError, "non-negative") { TestUser.query.first(-1) }
  end

  it "iterates the rows of a column select" do
    three_users

    rows = TestUser.select(:name).order_by(name: :asc)
    rows.map(&.name).should eq(["Ada", "Bob", "Cy"])
    rows.loaded?.should be_true
    rows.first(1).map(&.name).should eq(["Ada"])
    rows.includes?(rows.first(1).first).should be_true
    expect_raises(ArgumentError, "takes a TestUser::Row") { rows.includes?(TestUser.find_by!(name: "Ada")) }
  end
end
