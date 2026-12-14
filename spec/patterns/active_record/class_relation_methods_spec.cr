require "./spec_helper"

private def relation_user(name : String, age : Int32) : TestUser
  TestUser.create!(name: name, email: "#{name.downcase}@example.com", age: age, password: "password123", password_confirmation: "password123")
end

describe "relation methods called on the model class" do
  before_each do
    UserDB.users.create!
    UserDB.posts.create!
  end

  after_each do
    UserDB.posts.drop!
    UserDB.users.drop!
  end

  it "joins an association, with and without typed join conditions" do
    ada = relation_user("Ada", 30)
    bob = relation_user("Bob", 40)
    2.times { |i| Post.create!(title: "Ada #{i}", body: "b", user_id: ada.id!) }
    Post.create!(title: "Bob", body: "b", user_id: bob.id!)

    Post.joins(:user).count.should eq(3)
    Post.joins(:user) { user.name == "Ada" }.order_by(title: :asc).all.map(&.title).should eq(["Ada 0", "Ada 1"])
  end

  it "left joins an association, keeping rows with no match" do
    ada = relation_user("Ada", 30)
    relation_user("Bob", 40)
    Post.create!(title: "Ada", body: "b", user_id: ada.id!)

    TestUser.left_joins(:posts).order_by(name: :asc).all.map(&.name).should eq(["Ada", "Bob"])
    TestUser.left_joins(:posts) { posts.title == "Ada" }.count.should eq(2)
  end

  it "orders by typed columns" do
    relation_user("Ada", 30)
    relation_user("Bob", 40)

    TestUser.order_by(age: :desc).all.map(&.name).should eq(["Bob", "Ada"])
  end

  it "filters by primary key, one or many" do
    ada = relation_user("Ada", 30)
    bob = relation_user("Bob", 40)

    TestUser.where_primary_key(ada.id).all.map(&.name).should eq(["Ada"])
    TestUser.where_primary_key([ada.id!, bob.id!]).count.should eq(2)
    TestUser.where_primary_key([] of Int64).count.should eq(0)
  end

  it "reads distinct values" do
    relation_user("Ada", 30)
    relation_user("Bob", 30)
    relation_user("Cy", 40)

    TestUser.distinct_values(:age, as: Int32).sort.should eq([30, 40])
  end

  it "keeps the deprecated comparison helpers working" do
    relation_user("Ada", 30)
    relation_user("Bob", 40)

    TestUser.query.where_gt(:age, 30).all.map(&.name).should eq(["Bob"])
    TestUser.query.where_lt(:age, 40).all.map(&.name).should eq(["Ada"])
  end

  it "compares a column chosen at run time on the wrapped SQL query" do
    relation_user("Ada", 30)
    relation_user("Bob", 40)
    column = :age

    TestUser.query.tap(&.query.where_gt(column, 30)).all.map(&.name).should eq(["Bob"])
  end
end
