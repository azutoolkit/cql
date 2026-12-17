require "./spec_helper"

# Single-table inheritance: subclasses of a model that says `single_table_inheritance` share its table, the `type`
# column names each row's class, a subclass reads only its own rows (and its subclasses'), and every read through the
# hierarchy builds each row as its class.

StiDB = CQL::Schema.define(:sti_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("sti.db")) do
  table :sti_keepers do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :sti_vehicles do
    primary :id, Int64, auto_increment: true
    text :name
    text :kind, null: true
  end

  table :sti_animals do
    primary :id, Int64, auto_increment: true
    text :name
    text :type, null: true
    integer :volume, null: true
    bigint :sti_keeper_id, null: true
  end
end

class StiKeeper
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StiDB, table: :sti_keepers

  property name : String = ""
  has_many :animals, StiAnimal, foreign_key: :sti_keeper_id
  has_many :dogs, StiDog, foreign_key: :sti_keeper_id

  def initialize(@name : String = "")
  end
end

class StiAnimal
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StiDB, table: :sti_animals

  property name : String = ""
  property type : String?
  property sti_keeper_id : Int64?
  belongs_to :keeper, StiKeeper, :sti_keeper_id

  single_table_inheritance

  def initialize(@name : String = "", @sti_keeper_id : Int64? = nil)
  end
end

class StiDog < StiAnimal
  property volume : Int32?
end

class StiPuppy < StiDog
end

# Stored under a name of its own.
class StiCat < StiAnimal
  def self.sti_name : String
    "cat"
  end
end

class StiVehicle
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: StiDB, table: :sti_vehicles

  property name : String = ""
  property kind : String?

  single_table_inheritance :kind

  def initialize(@name : String = "")
  end
end

class StiTruck < StiVehicle
end

describe "single-table inheritance" do
  before_each do
    StiDB.sti_keepers.create!
    StiDB.sti_animals.create!
    StiDB.sti_vehicles.create!
    ada = StiKeeper.new("ada").tap(&.save!)
    StiAnimal.new("generic", ada.id).save!
    StiDog.new("rex", ada.id).tap(&.volume=(9)).save!
    StiPuppy.new("bit").save!
    StiCat.create!(name: "tom")
  end

  after_each do
    StiDB.sti_vehicles.drop!
    StiDB.sti_animals.drop!
    StiDB.sti_keepers.drop!
  end

  it "stores a subclass's name when it is created, and leaves the base model's column alone" do
    StiAnimal.order_by(id: :asc).all.map(&.type).should eq([nil, "StiDog", "StiPuppy", "cat"])
  end

  it "reads each row of the base model as its class" do
    animals = StiAnimal.order_by(id: :asc).all
    animals.map(&.class).should eq([StiAnimal, StiDog, StiPuppy, StiCat])
    animals[1].as(StiDog).volume.should eq(9)
  end

  it "reads a subclass's rows and its subclasses', as their classes" do
    StiDog.order_by(id: :asc).all.map(&.class).should eq([StiDog, StiPuppy])
    StiPuppy.all.map(&.name).should eq(["bit"])
    StiCat.all.map(&.name).should eq(["tom"])
    StiDog.count.should eq(2)
    StiDog.where(name: "tom").first.should be_nil
  end

  it "builds the class in every read of a record" do
    rex = StiDog.find_by!(name: "rex")
    StiAnimal.find!(rex.id!).should be_a(StiDog)
    StiAnimal.find(rex.id!).should be_a(StiDog)
    StiAnimal.find_by(name: "bit").should be_a(StiPuppy)
    StiAnimal.order_by(id: :asc).last!.should be_a(StiCat)
    StiAnimal.order_by(id: :asc).first!.should be_a(StiAnimal)
    StiDog.order_by(id: :asc).last!.should be_a(StiPuppy)
    found = [] of String
    StiAnimal.find_each(batch_size: 2) { |animal| found << animal.class.name }
    found.should eq(["StiAnimal", "StiDog", "StiPuppy", "StiCat"])
  end

  it "builds the class of associated records, preloaded, eager loaded or read" do
    keeper = StiKeeper.first!
    keeper.animals.to_a.map(&.class).should eq([StiAnimal, StiDog])
    StiKeeper.preload(:animals).first!.animals.map(&.class).should eq([StiAnimal, StiDog])
    StiKeeper.eager_load(:animals).first!.animals.map(&.class).should eq([StiAnimal, StiDog])
    StiAnimal.eager_load(:keeper).order_by(id: :asc).all.map(&.class).should eq([StiAnimal, StiDog, StiPuppy, StiCat])
  end

  it "keeps a subclass's writes on its rows" do
    rex = StiDog.find_by!(name: "rex")
    rex.volume = 11
    rex.save!
    StiAnimal.find!(rex.id!).as(StiDog).volume.should eq(11)
    StiDog.where(name: "bit").update_all(name: "bitsy").should eq(1)
    StiDog.query.delete_all.should eq(2)
    StiAnimal.all.map(&.class).should eq([StiAnimal, StiCat])
  end

  it "keeps a subclass's table-wide writes off the other classes' rows" do
    tom = StiCat.find_by!(name: "tom")
    StiDog.delete!(tom.id!).rows_affected.should eq(0)
    StiDog.update_all({:volume => 1} of Symbol => DB::Any).rows_affected.should eq(2)
    StiDog.update_by({:name => "tom"} of Symbol => DB::Any, {:volume => 2} of Symbol => DB::Any).rows_affected.should eq(0)
    StiDog.delete_by!(name: "tom").rows_affected.should eq(0)
    StiDog.delete_by!({:name => "tom"} of Symbol => DB::Any).rows_affected.should eq(0)
    StiPuppy.delete_all.rows_affected.should eq(1)
    StiDog.delete_all.rows_affected.should eq(1)
    StiAnimal.order_by(id: :asc).pluck(:name, as: String).should eq(["generic", "tom"])
    StiAnimal.delete_all.rows_affected.should eq(2)
  end

  it "reads only a subclass's rows through an association to it" do
    StiCat.new("felix", StiKeeper.first!.id).save!
    keeper = StiKeeper.first!
    keeper.dogs.to_a.map(&.name).should eq(["rex"])
    keeper.dogs.count.should eq(1)
    keeper.dogs.where(name: "felix").to_a.should be_empty
    StiKeeper.preload(:dogs).first!.dogs.map(&.name).should eq(["rex"])
  end

  it "keeps an association's writes to a subclass off the other classes' rows" do
    keeper = StiKeeper.first!
    StiCat.new("felix", keeper.id).save!
    keeper.dogs.nullify_all.should eq(1)
    StiAnimal.find_by!(name: "felix").sti_keeper_id.should eq(keeper.id)
    keeper.dogs.ids = [StiAnimal.find_by!(name: "felix").id!, StiDog.find_by!(name: "rex").id!]
    StiAnimal.where(sti_keeper_id: keeper.id).order_by(name: :asc).pluck(:name, as: String).should eq(["felix", "generic", "rex"])
    keeper.dogs.delete_all.should eq(1)
    StiAnimal.where(sti_keeper_id: keeper.id).order_by(name: :asc).pluck(:name, as: String).should eq(["felix", "generic"])
  end

  it "builds each row as its class through pagination and an association's find_by" do
    StiAnimal.page(1, 10).map(&.class).should eq([StiAnimal, StiDog, StiPuppy, StiCat])
    StiKeeper.first!.animals.find_by(name: "rex").should be_a(StiDog)
  end

  it "builds each row of a joined DISTINCT relation as its class" do
    StiAnimal.joins(:keeper).distinct.order_by(id: :asc).all.map(&.class).should eq([StiAnimal, StiDog])
  end

  it "keeps an existing row's class when a subclass upserts over it" do
    tom = StiCat.find_by!(name: "tom")
    StiDog.upsert_all([{:id => tom.id, :name => "tomcat"} of Symbol => DB::Any], on_conflict: :id)
    StiAnimal.find!(tom.id!).should be_a(StiCat)
    StiAnimal.find!(tom.id!).name.should eq("tomcat")
  end

  it "keeps a subclass relation's writes on its rows after its conditions are removed" do
    StiDog.unscope(:where).delete_all.should eq(2)
    StiAnimal.order_by(id: :asc).pluck(:name, as: String).should eq(["generic", "tom"])
  end

  it "raises SubclassNotFound for another class's row read through a subclass" do
    error = expect_raises(CQL::SubclassNotFound) { StiDog.unscope(:where).order_by(id: :asc).all }
    error.message.to_s.should contain("that row's class is not StiDog or a subclass of it")
  end

  it "stores a subclass's name in rows it inserts in bulk, unless a row names one" do
    StiDog.insert_all([{name: "ace"}])
    StiDog.insert_all([{:name => "max", :type => "cat"} of Symbol => DB::Any])
    StiAnimal.find_by!(name: "ace").should be_a(StiDog)
    StiAnimal.find_by!(name: "max").should be_a(StiCat)
  end

  it "uses the column single_table_inheritance names" do
    StiTruck.create!(name: "big")
    StiVehicle.new("car").save!
    StiVehicle.order_by(id: :asc).all.map(&.class).should eq([StiTruck, StiVehicle])
    StiTruck.all.map(&.kind).should eq(["StiTruck"])
  end

  it "filters a subclass by its names in PostgreSQL's SQL" do
    generator = Expression::Generator.new(CQL::Adapter::Postgres)
    StiDog.where(name: "rex").to_sql(generator).should eq({
      "SELECT sti_animals.id, sti_animals.name, sti_animals.type, sti_animals.volume, sti_animals.sti_keeper_id " \
      "FROM sti_animals WHERE (sti_animals.type IN ($1, $2)) AND (sti_animals.name = $3)",
      ["StiDog", "StiPuppy", "rex"] of DB::Any,
    })
  end

  it "reads columns other than records as they are" do
    StiDog.order_by(name: :asc).pluck(:name, as: String).should eq(["bit", "rex"])
    StiAnimal.select(:name).to_a.size.should eq(4)
  end

  it "raises SubclassNotFound for a name no class has" do
    StiDB.exec("UPDATE sti_animals SET type = 'StiBird' WHERE name = 'tom'")
    error = expect_raises(CQL::SubclassNotFound) { StiAnimal.find_by!(name: "tom") }
    error.model.should eq("StiAnimal")
    error.column.should eq(:type)
    error.value.should eq("StiBird")
  end

  it "answers the hierarchy's names" do
    StiAnimal.inheritance_column.should eq(:type)
    StiDog.sti_name.should eq("StiDog")
    StiCat.sti_name.should eq("cat")
    StiAnimal.cql_sti_names.should be_nil
    StiDog.cql_sti_names.should eq(["StiDog", "StiPuppy"])
    StiKeeper.inheritance_column.should be_nil
  end
end
