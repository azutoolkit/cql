require "./spec_helper"

# A model property typed `JSON::Any` maps a JSON column: read from the column's text (or the driver's document) and
# written as JSON text, with no converter annotation.

JsonAttrDB = CQL::Schema.define(:json_attr_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("json_attr.db")) do
  table :json_docs do
    primary :id, Int64, auto_increment: true
    text :title
    json :settings, null: true
    json :tags
  end
end

class JsonDoc
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: JsonAttrDB, table: :json_docs

  property title : String = ""
  property settings : JSON::Any?
  property tags : JSON::Any = JSON.parse("[]")

  def initialize(@title : String = "")
  end
end

describe "JSON attributes" do
  before_each { JsonAttrDB.json_docs.create! }
  after_each { JsonAttrDB.json_docs.drop! }

  it "writes a document as JSON text and reads it back" do
    doc = JsonDoc.new("a")
    doc.settings = JSON.parse(%({"theme": "dark", "size": 12}))
    doc.tags = JSON.parse(%(["x", "y"]))
    doc.save!

    settings_text = %({"theme":"dark","size":12})
    tags_text = %(["x","y"])
    JsonAttrDB.query.from(:json_docs).select(:settings, :tags).where(id: doc.id!).first!(as: {String, String})
      .should eq({settings_text, tags_text})
    found = JsonDoc.find!(doc.id!)
    found.settings.try(&.["theme"]).should eq("dark")
    found.tags.as_a.map(&.as_s).should eq(["x", "y"])
  end

  it "keeps a nil document nil" do
    doc = JsonDoc.new("b").tap(&.save!)
    JsonDoc.find!(doc.id!).settings.should be_nil
  end

  it "writes documents through keyword writes and updates" do
    created = JsonDoc.create!(title: "c", settings: JSON.parse(%({"a": 1})), tags: JSON.parse("[1]"))
    JsonDoc.find!(created.id!).settings.try(&.["a"]).should eq(1)
    JsonDoc.update!(created.id!, settings: JSON.parse(%({"a": 2})))
    JsonDoc.find!(created.id!).settings.try(&.["a"]).should eq(2)
    JsonDoc.where(id: created.id!).update_all(tags: JSON.parse("[2, 3]"))
    JsonDoc.find!(created.id!).tags.as_a.size.should eq(2)
    JsonDoc.insert_all([{title: "d", tags: JSON.parse("[]")}])
    JsonDoc.find_by!(title: "d").tags.as_a.should be_empty
  end

  it "tracks a replaced document as a change and saves it" do
    doc = JsonDoc.create!(title: "e", settings: JSON.parse(%({"a": 1})), tags: JSON.parse("[]"))
    found = JsonDoc.find!(doc.id!)
    found.changed?.should be_false
    found.settings = JSON.parse(%({"a": 3}))
    found.changed?.should be_true
    found.save!
    JsonDoc.find!(doc.id!).settings.try(&.["a"]).should eq(3)
  end

  it "saves a document edited in place" do
    doc = JsonDoc.create!(title: "f", settings: JSON.parse(%({"a": 1})), tags: JSON.parse("[]"))
    found = JsonDoc.find!(doc.id!)
    found.settings.not_nil!.as_h["a"] = JSON::Any.new(5_i64)
    found.changed?.should be_true
    found.save!
    JsonDoc.find!(doc.id!).settings.try(&.["a"]).should eq(5)
  end

  it "parses JSON text given to attributes and leaves other text unassigned" do
    doc = JsonDoc.new("g")
    doc.attributes({:settings => %({"b": 2})} of Symbol => DB::Any)
    doc.settings.try(&.["b"]).should eq(2)
    doc.attributes({:settings => "not json"} of Symbol => DB::Any)
    doc.settings.try(&.["b"]).should eq(2)
  end

  it "re-reads a document on reload! and restore_attributes" do
    doc = JsonDoc.create!(title: "h", settings: JSON.parse(%({"c": 1})), tags: JSON.parse("[]"))
    found = JsonDoc.find!(doc.id!)
    found.settings = JSON.parse(%({"c": 9}))
    found.restore_attributes
    found.settings.try(&.["c"]).should eq(1)
    found.changed?.should be_false
    found.settings = JSON.parse(%({"c": 7}))
    found.reload!
    found.settings.try(&.["c"]).should eq(1)
  end
end
