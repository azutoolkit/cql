require "../spec_helper"
require "../support/native_database"

# JSON attributes against a real PostgreSQL (DATABASE_URL), in a jsonb column, on both drivers: the pg shard and
# CQL's native engine. Pending without a server.

JsonLiveDB = CQL::Schema.define(
  :json_live,
  adapter: postgres_available? ? CQL::Adapter::Postgres : CQL::Adapter::SQLite,
  uri: postgres_available? ? postgres_database_url : spec_sqlite_uri("json_live_fallback.db")
) do
  table :json_live_docs do
    primary :id, Int64, auto_increment: true
    text :title
    json :settings, null: true
  end
end

class JsonLiveDoc
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: JsonLiveDB, table: :json_live_docs

  property title : String = ""
  property settings : JSON::Any?

  store_accessor :settings, theme : String = "light", size : Int32?

  def initialize(@title = "")
  end
end

describe "JSON attributes on a live PostgreSQL" do
  it "writes and reads a jsonb document on both drivers" do
    require_postgres!
    JsonLiveDB.exec("DROP TABLE IF EXISTS json_live_docs")
    JsonLiveDB.json_live_docs.create!
    begin
      doc = JsonLiveDoc.new("a")
      doc.settings = JSON.parse(%({"theme": "dark"}))
      doc.save!
      JsonLiveDoc.create!(title: "b", settings: JSON.parse(%({"n": 1})))
      JsonLiveDoc.find!(doc.id!).settings.try(&.["theme"]).should eq("dark")
      JsonLiveDoc.update!(doc.id!, settings: JSON.parse(%({"theme": "light"})))
      JsonLiveDoc.find!(doc.id!).settings.try(&.["theme"]).should eq("light")

      typed = JsonLiveDoc.find!(doc.id!)
      typed.size = 3
      typed.save!
      JsonLiveDoc.find!(doc.id!).size.should eq(3)

      open_native(postgres_database_url) do |native|
        JsonLiveDoc.on(native).find!(doc.id!).theme.should eq("light")
        JsonLiveDoc.on(native).find!(doc.id!).size.should eq(3)
        created = JsonLiveDoc.on(native).create!(title: "c", settings: JSON.parse(%({"n": 2})))
        JsonLiveDoc.on(native).find!(created.id!).settings.try(&.["n"]).should eq(2)
      end
    ensure
      JsonLiveDB.exec("DROP TABLE IF EXISTS json_live_docs")
    end
  end
end
