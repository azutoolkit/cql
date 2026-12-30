require "../spec_helper"

RelationSoftDB = CQL::Schema.define(:relation_soft_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("relation_soft.db")) do
  table :relation_shelves do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :relation_books do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :relation_shelf_id, null: true
    timestamp :deleted_at, null: true
  end
end

class RelationBook
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context RelationSoftDB, :relation_books

  property title : String = ""
  property relation_shelf_id : Int64?

  scope :titled, ->(value : String) { where(title: value) }

  def initialize(@title : String = "", @relation_shelf_id : Int64? = nil)
  end
end

class RelationShelf
  include CQL::ActiveRecord::Model(Int64)
  db_context RelationSoftDB, :relation_shelves

  property name : String = ""

  has_many :books, RelationBook, foreign_key: :relation_shelf_id

  def initialize(@name : String = "")
  end
end

private def relation_owner(name : String) : TestUser
  TestUser.create!(name: name, email: "#{name.downcase}@example.com", age: 30, password: "password123", password_confirmation: "password123")
end

describe "an association collection as a relation" do
  before_each do
    UserDB.users.create!
    UserDB.posts.create!
  end

  after_each do
    UserDB.posts.drop!
    UserDB.users.drop!
  end

  it "returns a QueryBuilder scoped to the parent from where, order, limit and offset" do
    ada = relation_owner("Ada")
    bob = relation_owner("Bob")
    3.times { |i| ada.posts.create(title: "Ada #{i}", body: "b") }
    bob.posts.create(title: "Bob", body: "b")

    ada.posts.where(body: "b").should be_a(CQL::ActiveRecord::Queryable::QueryBuilder(Post))
    ada.posts.where(body: "b").count.should eq(3)
    ada.posts.order(title: :desc).limit(2).all.map(&.title).should eq(["Ada 2", "Ada 1"])
    ada.posts.order_by(title: :asc).offset(1).limit(1).pluck(:title, as: String).should eq(["Ada 1"])
  end

  it "takes typed blocks and every relation method after the scope" do
    ada = relation_owner("Ada")
    relation_owner("Bob").posts.create(title: "Hello", body: "b")
    ada.posts.create(title: "Hello", body: "b")
    ada.posts.create(title: "Other", body: "b")

    ada.posts.where { title == "Hello" }.count.should eq(1)
    ada.posts.query.where { title.like("O%") }.first.try(&.title).should eq("Other")
    ada.posts.where(title: "Hello").exists?.should be_true
    ada.posts.where.not(title: "Hello").map(&.title).should eq(["Other"])
  end

  it "keeps the old all(Target) call shape" do
    ada = relation_owner("Ada")
    ada.posts.create(title: "Hello", body: "b")

    ada.posts.where(title: "Hello").all(Post).map(&.title).should eq(["Hello"])
  end

  it "scopes a many-to-many collection through its join table" do
    UserDB.movies.create!
    UserDB.actors.create!
    UserDB.movies_actor.create!
    matrix = Movie.new("The Matrix", 1999).tap(&.create!)
    other = Movie.new("Speed", 1994).tap(&.create!)
    matrix.actors.create(name: "Keanu", age: 58)
    matrix.actors.create(name: "Carrie", age: 55)
    other.actors.create(name: "Sandra", age: 59)

    matrix.actors.order_by(name: :asc).all.map(&.name).should eq(["Carrie", "Keanu"])
    matrix.actors.where { age > 56 }.pluck(:name, as: String).should eq(["Keanu"])
    matrix.actors.where(age: 50..60).count.should eq(2)
    matrix.actors.where(name: "Sandra").exists?.should be_false
    matrix.actors.order_by(name: :asc).limit(1).count.should eq(1)
    matrix.actors.query.ids.size.should eq(2)
  ensure
    UserDB.movies_actor.drop!
    UserDB.actors.drop!
    UserDB.movies.drop!
  end

  it "renders the parent filter before the caller's conditions in another dialect" do
    ada = relation_owner("Ada")

    ada.posts.where(title: "Hello").to_sql(Expression::Generator.new(CQL::Adapter::Postgres)).should eq({
      "SELECT posts.id, posts.title, posts.body, posts.user_id FROM posts WHERE (posts.user_id = $1) AND (posts.title = $2)",
      [ada.id!, "Hello"] of DB::Any,
    })
  end
end

describe "an association relation on soft-deletable targets" do
  before_each do
    RelationSoftDB.relation_shelves.create!
    RelationSoftDB.relation_books.create!
  end

  after_each do
    RelationSoftDB.relation_books.drop!
    RelationSoftDB.relation_shelves.drop!
  end

  it "hides soft-deleted targets from every read, as a preload does" do
    shelf = RelationShelf.create!(name: "A")
    kept = shelf.books.create(title: "Kept")
    gone = shelf.books.create(title: "Gone")
    gone.delete!
    preloaded = RelationShelf.preload(:books).to_a.first
    preloaded.books.map(&.title).should eq(["Kept"])

    unloaded = RelationShelf.find!(shelf.id!)
    unloaded.books.count.should eq(1)
    unloaded.books_count.should eq(1)
    unloaded.books.where(relation_shelf_id: shelf.id).pluck(:title, as: String).should eq(["Kept"])
    unloaded.books.find(title: "Gone").should be_empty
    unloaded.books.find_by(title: "Gone").should be_nil
    unloaded.books.exists?(title: "Gone").should be_false
    unloaded.books_loaded?.should be_false
    unloaded.books.map(&.title).should eq(["Kept"])
    unloaded.books.ids.should eq([kept.id!])
    unloaded.books.includes?(gone).should be_false

    kept.delete!
    RelationShelf.find!(shelf.id!).books_any?.should be_false
  end

  it "reaches the soft-deleted targets through with_deleted" do
    shelf = RelationShelf.create!(name: "A")
    shelf.books.create(title: "Gone").delete!

    RelationBook.with_deleted.where(relation_shelf_id: shelf.id).pluck(:title, as: String).should eq(["Gone"])
  end

  it "finds every visible target without attributes" do
    shelf = RelationShelf.create!(name: "A")
    kept = shelf.books.create(title: "Kept")
    shelf.books.create(title: "Gone").delete!

    shelf.books.find.map(&.id).should eq([kept.id])
    shelf.books.find_by.try(&.id).should eq(kept.id)
  end

  it "removes a soft-deleted target, and no other shelf's" do
    shelf = RelationShelf.create!(name: "A")
    gone = shelf.books.create(title: "Gone")
    gone.delete!
    other = RelationShelf.create!(name: "B").books.create(title: "Other")

    RelationShelf.find!(shelf.id!).books.remove([gone, other])

    RelationBook.with_deleted.find!(gone.id!).relation_shelf_id.should be_nil
    RelationBook.find!(other.id!).relation_shelf_id.should_not be_nil
  end

  it "updates only the rows it reads, as the model class does" do
    shelf = RelationShelf.create!(name: "A")
    shelf.books.create(title: "Kept")
    shelf.books.create(title: "Gone").delete!

    shelf.books.update_all(title: "Association").should eq(1)
    RelationBook.only_deleted.pluck(:title, as: String).should eq(["Gone"])
  end

  it "chains a scope after the association's where, keeping the parent filter" do
    shelf = RelationShelf.create!(name: "A")
    shelf.books.create(title: "Hello")
    RelationShelf.create!(name: "B").books.create(title: "Hello")

    shelf.books.where(deleted_at: nil).titled("Hello").count.should eq(1)
    shelf.books.query.titled("Hello").count.should eq(1)
  end
end
