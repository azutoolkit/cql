require "./spec_helper"

private def replace_user(name : String, age : Int32) : TestUser
  TestUser.create!(name: name, email: "#{name.downcase}@example.com", age: age, password: "password123", password_confirmation: "password123")
end

private def where_sql(relation) : String
  relation.to_sql.partition(" FROM users").last
end

describe "rewhere, reselect, regroup and only" do
  # TestUser destroys its posts when deleted, so their table must exist
  before_each do
    UserDB.users.create!
    UserDB.posts.create!
    replace_user("Ada", 30)
    replace_user("Bob", 40)
  end

  after_each do
    UserDB.posts.drop!
    UserDB.users.drop!
  end

  describe "rewhere" do
    it "replaces the conditions on the named columns and keeps the others" do
      relation = TestUser.where(name: "Ada").where { age > 20 }.rewhere(name: "Bob")
      where_sql(relation).should eq(" WHERE (users.age > ?) AND (users.name = ?)")
      relation.map(&.name).should eq(["Bob"])

      where_sql(TestUser.where(age: 1..50).where(name: "Ada").rewhere(age: 35..)).should eq(
        " WHERE (users.name = ?) AND (users.age >= ?)")
      where_sql(TestUser.where(name: "Ada").rewhere({"name" => "Bob"} of String | Symbol => DB::Any | Array(DB::Any))).should eq(
        " WHERE users.name = ?")
    end

    it "keeps raw SQL and OR groups" do
      relation = TestUser.where("name = ?", "Ada").where { (name == "Ada") | (age > 1) }.rewhere(name: "Bob")
      where_sql(relation).should eq(
        " WHERE ((name = ?) AND ((users.name = ?) OR (users.age > ?))) AND (users.name = ?)")
    end

    it "replaces typed, IN, NULL and negated conditions on the column" do
      where_sql(TestUser.where { name == "Ada" }.where(age: 30).rewhere(name: "Bob")).should eq(
        " WHERE (users.age = ?) AND (users.name = ?)")
      where_sql(TestUser.where(name: ["Ada", "Cy"]).rewhere(name: "Bob")).should eq(" WHERE users.name = ?")
      where_sql(TestUser.where(name: nil).rewhere(name: "Bob")).should eq(" WHERE users.name = ?")
      relation = TestUser.where.not(name: "Bob").where(age: 40).rewhere(name: "Bob")
      where_sql(relation).should eq(" WHERE (users.age = ?) AND (users.name = ?)")
      relation.map(&.name).should eq(["Bob"])
    end

    it "keeps a negation that also tests another column" do
      where_sql(TestUser.where.not(name: "Ada", age: 30).rewhere(name: "Bob")).should eq(
        " WHERE (NOT ((users.name = ?) AND (users.age = ?))) AND (users.name = ?)")
    end

    it "adds the condition when there was none" do
      where_sql(TestUser.query.rewhere(name: "Ada")).should eq(" WHERE users.name = ?")
      TestUser.rewhere(name: "Ada").count.should eq(1)
    end
  end

  it "reselect replaces the selected columns" do
    rows = TestUser.select(:id).reselect(:name).order_by(name: :asc)
    rows.to_sql.should start_with("SELECT users.name FROM users")
    rows.map(&.name).should eq(["Ada", "Bob"])
  end

  it "regroup replaces the grouping" do
    TestUser.query.group(:name).regroup(:age).to_sql.should end_with("GROUP BY users.age")
  end

  it "only keeps the named parts" do
    relation = TestUser.where(name: "Ada").order_by(age: :desc).limit(1).only(:where)
    where_sql(relation).should eq(" WHERE users.name = ?")
    TestUser.where(name: "Ada").limit(1).only(:where, :limit).to_sql.should end_with("WHERE users.name = ? LIMIT ?")
    expect_raises(ArgumentError, "Unknown part :wher") { TestUser.query.only(:wher) }
  end

  it "is offered on the model class" do
    TestUser.reselect(:name).to_sql.should start_with("SELECT users.name FROM users")
    TestUser.regroup(:age).to_sql.should end_with("GROUP BY users.age")
    TestUser.only(:where).count.should eq(2)
    TestUser.rewhere({"name" => "Bob"} of String | Symbol => DB::Any | Array(DB::Any)).count.should eq(1)
  end
end
