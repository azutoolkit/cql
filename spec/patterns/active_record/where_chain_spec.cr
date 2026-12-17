require "./spec_helper"

private def chain_user(name : String?, age : Int32) : TestUser
  TestUser.create!(name: name, email: "#{name || "anon"}@example.com", age: age, password: "password123", password_confirmation: "password123")
end

private def names(relation) : Array(String)
  relation.map(&.name.to_s).sort!
end

private def pg_sql(relation) : {String, Array(DB::Any)}
  relation.to_sql(Expression::Generator.new(CQL::Adapter::Postgres))
end

describe "where.not, where.missing, where.associated, or and and" do
  # TestUser destroys its posts when deleted, so their table must exist
  before_each do
    UserDB.users.create!
    UserDB.posts.create!
    chain_user("Ada", 30)
    chain_user("Bob", 40)
    chain_user("Cy", 50)
  end

  after_each do
    UserDB.posts.drop!
    UserDB.users.drop!
  end

  describe "where.not" do
    it "leaves out the rows matching all the pairs" do
      names(TestUser.where.not(name: "Ada")).should eq(["Bob", "Cy"])
      names(TestUser.where.not(name: "Bob", age: 40)).should eq(["Ada", "Cy"])
      names(TestUser.where.not(name: "Bob", age: 30)).should eq(["Ada", "Bob", "Cy"])
      names(TestUser.where.not({"age" => [30, 50] of DB::Any} of String | Symbol => DB::Any | Array(DB::Any))).should eq(["Bob"])
      names(TestUser.where(age: 40).where.not(name: "Ada")).should eq(["Bob"])
      names(TestUser.where.not(age: 35..45)).should eq(["Ada", "Cy"])
      TestUser.select(:name).where.not(name: "Ada").map(&.name.to_s).sort!.should eq(["Bob", "Cy"])
    end

    it "writes NOT around the ANDed pairs" do
      sql, params = pg_sql(TestUser.where.not(name: "Bob", age: 40))
      sql.should end_with("FROM users WHERE NOT ((users.name = $1) AND (users.age = $2))")
      params.should eq(["Bob", 40] of DB::Any)
    end

    it "takes a typed block" do
      names(TestUser.where.not { (age < 35) | (name == "Cy") }).should eq(["Bob"])
    end

    it "leaves out NULLs as SQL does, and keeps the non-NULL rows for nil" do
      chain_user(nil, 60)
      TestUser.where.not(name: "Ada").count.should eq(2)
      TestUser.where.not(name: nil).count.should eq(3)
    end

    it "needs a condition" do
      expect_raises(ArgumentError, "at least one condition") { TestUser.where.not }
    end
  end

  describe "where.missing and where.associated" do
    it "selects by whether an associated row exists" do
      ada = TestUser.find_by!(name: "Ada")
      bob = TestUser.find_by!(name: "Bob")
      Post.create!(title: "a", body: "b", user_id: ada.id)
      Post.create!(title: "c", body: "d", user_id: ada.id)
      Post.create!(title: "e", body: "f", user_id: bob.id)

      names(TestUser.where.missing(:posts)).should eq(["Cy"])
      names(TestUser.where.associated(:posts)).should eq(["Ada", "Ada", "Bob"])
      TestUser.where(age: 40).where.associated(:posts).map(&.name).should eq(["Bob"])
      Post.create!(title: "orphan", body: "x", user_id: nil)
      Post.where.missing(:user).map(&.title).should eq(["orphan"])
    end

    it "writes a LEFT JOIN with an IS NULL" do
      pg_sql(TestUser.where.missing(:posts)).first.should end_with(
        "FROM users LEFT JOIN posts ON posts.user_id = users.id WHERE posts.user_id IS NULL")
    end
  end

  describe "or and and" do
    it "combines two relations' conditions" do
      names(TestUser.where(name: "Ada").or(TestUser.where { age > 45 })).should eq(["Ada", "Cy"])
      names(TestUser.where("age > ?", 45).or(TestUser.where("name = ?", "Ada"))).should eq(["Ada", "Cy"])
      names(TestUser.where { age > 35 }.and(TestUser.where { age < 45 })).should eq(["Bob"])
      names(TestUser.where(name: "Ada").or(TestUser.query)).should eq(["Ada", "Bob", "Cy"])
      names(TestUser.query.and(TestUser.where(name: "Ada"))).should eq(["Ada"])
    end

    it "keeps the parameters in the order of the SQL" do
      sql, params = pg_sql(TestUser.where(name: "Ada").or(TestUser.where("age > ?", 45)).where(age: 50))
      sql.should end_with("FROM users WHERE ((users.name = $1) OR (age > $2)) AND (users.age = $3)")
      params.should eq(["Ada", 45, 50] of DB::Any)
    end

    it "refuses relations that differ in more than their conditions" do
      expect_raises(ArgumentError, "differ only in where and having") { TestUser.query.limit(1).or(TestUser.query) }
      expect_raises(ArgumentError, "differ only in where and having") { TestUser.joins(:posts).and(TestUser.where(age: 1)) }
      expect_raises(ArgumentError, "preload") { TestUser.query.or(TestUser.preload(:posts)) }
    end
  end
end
