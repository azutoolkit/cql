require "./spec_helper"

# A model subclass queries as its own class: `Dog.first!` is a `Dog`. A model that has subclasses still takes
# association names on its class methods and its relations.

SubclassQueryDB = CQL::Schema.define(:subclass_query_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("subclass_query.db")) do
  table :sq_owners do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :sq_animals do
    primary :id, Int64, auto_increment: true
    text :name
    bigint :sq_owner_id, null: true
  end

  table :sq_notes do
    primary :id, Int64, auto_increment: true
    text :body
    integer :version
  end
end

class SqOwner
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: SubclassQueryDB, table: :sq_owners

  property name : String = ""

  def initialize(@name : String = "")
  end
end

class SqAnimal
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: SubclassQueryDB, table: :sq_animals

  property name : String = ""
  property sq_owner_id : Int64? = nil
  belongs_to :owner, SqOwner, :sq_owner_id

  scope :named, ->(name : String) { where(name: name) }

  def initialize(@name : String = "", @sq_owner_id : Int64? = nil)
  end
end

class SqDog < SqAnimal
  def bark : String
    "#{name} barks"
  end
end

# Dirty tracking and optimistic locking replace `create!`, `update!` and `update_with_lock!`: a subclass keeps them.
class SqNote
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  include CQL::ActiveRecord::OptimisticLocking
  db_context schema: SubclassQueryDB, table: :sq_notes

  property body : String = ""
  property version : Int32 = 1

  optimistic_locking version_column: :version

  def initialize(@body : String = "")
  end
end

class SqMemo < SqNote
  def shout : String
    body.upcase
  end
end

describe "model subclass queries" do
  before_each do
    SubclassQueryDB.sq_owners.create!
    SubclassQueryDB.sq_animals.create!
    SubclassQueryDB.sq_notes.create!
    ada = SqOwner.new("ada").tap(&.save!)
    SqAnimal.new("rex", ada.id!).save!
    SqAnimal.new("tom").save!
  end

  after_each do
    SubclassQueryDB.sq_notes.drop!
    SubclassQueryDB.sq_animals.drop!
    SubclassQueryDB.sq_owners.drop!
  end

  # Without single-table inheritance a subclass's query reads every row of the shared table.
  it "reads, finds and creates records of the subclass" do
    typeof(SqDog.query).to_s.should eq("CQL::ActiveRecord::Queryable::QueryBuilder(SqDog)")
    SqDog.first!.bark.should eq("rex barks")
    SqDog.find!(SqDog.first!.id!).bark.should eq("rex barks")
    SqDog.where(name: "tom").all.map(&.bark).should eq(["tom barks"])
    SqDog.create!(name: "bo").bark.should eq("bo barks")
    SqDog.find_or_create_by(name: "kit").bark.should eq("kit barks")
    SqDog.page(1, 1).map(&.bark).should eq(["rex barks"])
    SqDog.build(name: "a", &.name=("b")).bark.should eq("b barks")
    SqDog.named("tom").first!.bark.should eq("tom barks")
  end

  it "yields records of the subclass to the class methods that take a block" do
    names = [] of String
    SqDog.find_each(batch_size: 1) { |dog| names << dog.bark }
    SqDog.find_in_batches(batch_size: 1) { |dogs| names << dogs.first.bark }
    SqDog.each { |dog| names << dog.bark }
    names.sort.should eq(["rex barks", "rex barks", "rex barks", "tom barks", "tom barks", "tom barks"])
    SqDog.first_or_create(name: "rex", &.name=("x")).bark.should eq("rex barks")
  end

  it "reads and creates records of the subclass through a binding" do
    bound = SqDog.on(CQL::Binding.new(SubclassQueryDB))
    bound.find!(SqDog.first!.id!).bark.should eq("rex barks")
    bound.where(name: "tom").first!.bark.should eq("tom barks")
  end

  it "keeps a dirty-tracking and optimistically locked parent's writes on the subclass" do
    memo = SqMemo.create!(SqMemo.new("hi"))
    memo.shout.should eq("HI")
    memo.changed?.should be_false
    memo.body = "yo"
    SqMemo.update!(memo).shout.should eq("YO")
    SqMemo.find!(memo.id!).body.should eq("yo")
    memo.body = "hey"
    SqMemo.update_with_lock!(memo)
    SqMemo.find!(memo.id!).version.should eq(2)
  end

  it "updates through the subclass" do
    id = SqDog.first!.id!
    SqDog.update!(id, name: "max")
    SqDog.find!(id).bark.should eq("max barks")
  end

  it "takes association names on the class methods of a model that has subclasses" do
    SqAnimal.joins(:owner).count.should eq(1)
    SqAnimal.left_joins(:owner) { owner.name == "ada" }.count.should eq(2)
    SqAnimal.preload(:owner).order_by(name: :asc).all.map { |animal| animal.owner.try(&.name) }.should eq(["ada", nil])
    SqAnimal.eager_load(:owner).order_by(name: :asc).all.map { |animal| animal.owner.try(&.name) }.should eq(["ada", nil])
    SqAnimal.on(CQL::Binding.new(SubclassQueryDB)).joins(:owner).count.should eq(1)
  end

  it "takes association names as text on a relation of a model that has subclasses" do
    SqAnimal.where(name: "rex").preload("owner").first!.owner.try(&.name).should eq("ada")
    SqAnimal.query.where.missing("owner").all.map(&.name).should eq(["tom"])
    SqAnimal.select(:name).order_by(name: :asc).to_a.map(&.name).should eq(["rex", "tom"])
  end

  it "takes association names as literals on a relation of a subclass" do
    SqDog.where(name: "rex").preload(:owner).first!.owner.try(&.name).should eq("ada")
    SqDog.query.where.missing(:owner).all.map(&.bark).should eq(["tom barks"])
  end

  it "inserts in bulk through a model that has subclasses" do
    SqAnimal.insert_all([{name: "zed", sq_owner_id: nil}]).should eq(1)
    SqAnimal.count.should eq(3)
  end
end
