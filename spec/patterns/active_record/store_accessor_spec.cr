require "./spec_helper"

# `store_accessor`: typed getters and setters over keys of a JSON document property.

StoreDB = CQL::Schema.define(:store_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("store.db")) do
  table :store_users do
    primary :id, Int64, auto_increment: true
    text :name
    json :settings, null: true
    json :prefs
  end
end

class StoreUser
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: StoreDB, table: :store_users

  property name : String = ""
  property settings : JSON::Any?
  property prefs : JSON::Any = JSON.parse("{}")

  store_accessor :settings, theme : String = "light", font_size : Int32?, ratio : Float64?, beta : Bool = false
  store_accessor :prefs, locale : String?, visits : Int64 = 0, extra : JSON::Any?

  def initialize(@name : String = "")
  end
end

# Accessors over a property its parent declares.
class StoreAdmin < StoreUser
  store_accessor :settings, level : Int32 = 1
end

describe "store_accessor" do
  before_each { StoreDB.store_users.create! }
  after_each { StoreDB.store_users.drop! }

  it "reads defaults and nil from an empty or missing document" do
    user = StoreUser.new("a")
    user.theme.should eq("light")
    user.font_size.should be_nil
    user.beta.should be_false
    user.locale.should be_nil
    user.visits.should eq(0)
  end

  it "writes keys into the document, saves and reads them back" do
    user = StoreUser.new("a")
    user.theme = "dark"
    user.font_size = 14
    user.ratio = 1.5
    user.beta = true
    user.locale = "pt"
    user.visits = 3_i64
    user.extra = JSON.parse(%({"k": [1]}))
    user.save!

    StoreDB.query.from(:store_users).select(:settings).get(String).should eq(%({"theme":"dark","font_size":14,"ratio":1.5,"beta":true}))
    found = StoreUser.find!(user.id!)
    {found.theme, found.font_size, found.ratio, found.beta, found.locale, found.visits}.should eq({"dark", 14, 1.5, true, "pt", 3_i64})
    found.extra.try(&.["k"]).try(&.as_a.size).should eq(1)
  end

  it "removes a key when a nilable accessor is set to nil, keeping the others" do
    user = StoreUser.new("a")
    user.font_size = 12
    user.theme = "dark"
    user.font_size = nil
    user.settings.should eq(JSON.parse(%({"theme": "dark"})))
  end

  it "reads a missing, null or mistyped stored value as the default" do
    StoreDB.exec(%(INSERT INTO store_users (name, settings, prefs) VALUES ('x', '{"theme": null, "font_size": "big", "ratio": 2}', '{"visits": 99999999999}')))
    user = StoreUser.first!
    user.theme.should eq("light")
    user.font_size.should be_nil
    user.ratio.should eq(2.0)
    user.visits.should eq(99_999_999_999_i64)
  end

  it "keeps other keys of the document and treats a non-object document as empty" do
    StoreDB.exec(%(INSERT INTO store_users (name, settings, prefs) VALUES ('x', '{"other": 1}', '[1, 2]')))
    user = StoreUser.first!
    user.theme = "dark"
    user.settings.should eq(JSON.parse(%({"other": 1, "theme": "dark"})))
    user.locale.should be_nil
    user.locale = "en"
    user.prefs.should eq(JSON.parse(%({"locale": "en"})))
  end

  it "marks the document changed through dirty tracking" do
    user = StoreUser.new("a").tap(&.save!)
    found = StoreUser.find!(user.id!)
    found.changed?.should be_false
    found.theme = "dark"
    found.changed?.should be_true
    found.save!
    StoreUser.find!(user.id!).theme.should eq("dark")
  end

  it "leaves a NULL document NULL when a missing key is cleared" do
    user = StoreUser.new("a").tap(&.save!)
    found = StoreUser.find!(user.id!)
    found.font_size = nil
    found.settings.should be_nil
    found.changed?.should be_false
  end

  it "reads an out-of-range Int32 and a stored JSON null as the default" do
    StoreDB.exec(%(INSERT INTO store_users (name, settings, prefs) VALUES ('x', '{"font_size": 99999999999}', '{"extra": null}')))
    user = StoreUser.first!
    user.font_size.should be_nil
    user.extra.should be_nil
  end

  it "defines accessors in a subclass over its parent's property" do
    admin = StoreAdmin.new("root")
    admin.level.should eq(1)
    admin.level = 3
    admin.theme = "dark"
    admin.settings.should eq(JSON.parse(%({"level": 3, "theme": "dark"})))
  end

  it "does not change a document assigned earlier" do
    user = StoreUser.new("a")
    user.theme = "dark"
    before = user.settings
    user.theme = "blue"
    before.try(&.["theme"]).should eq("dark")
  end

  it "refuses an accessor before its property, an unsupported type and a non-nilable one without a default" do
    [
      {<<-CRYSTAL, "`settings` has no property yet"},
        class EarlyStore
          include CQL::ActiveRecord::Model(Int64)
          store_accessor :settings, theme : String?
          property settings : JSON::Any?
        end
        CRYSTAL
      {<<-CRYSTAL, "`seen` is a Time"},
        class TimeStore
          include CQL::ActiveRecord::Model(Int64)
          property settings : JSON::Any?
          store_accessor :settings, seen : Time?
        end
        CRYSTAL
      {<<-CRYSTAL, "`name` is already a method of NameStore"},
        class NameStore
          include CQL::ActiveRecord::Model(Int64)
          property name : String = ""
          property settings : JSON::Any?
          store_accessor :settings, name : String?
        end
        CRYSTAL
      {<<-CRYSTAL, "`theme` is already a method of TwiceStore"},
        class TwiceStore
          include CQL::ActiveRecord::Model(Int64)
          property settings : JSON::Any?
          property prefs : JSON::Any?
          store_accessor :settings, theme : String?
          store_accessor :prefs, theme : String?
        end
        CRYSTAL
      {<<-CRYSTAL, "`mixed` is a String | Int32"},
        class UnionStore
          include CQL::ActiveRecord::Model(Int64)
          property settings : JSON::Any?
          store_accessor :settings, mixed : String | Int32
        end
        CRYSTAL
      {<<-CRYSTAL, "`size : Int32` needs a default"},
        class BareStore
          include CQL::ActiveRecord::Model(Int64)
          property settings : JSON::Any?
          store_accessor :settings, size : Int32
        end
        CRYSTAL
      {<<-CRYSTAL, "has no column `theme`"},
        StoreDB = CQL::Schema.define(:store_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./x.db") do
          table :store_users do
            primary :id, Int64, auto_increment: true
            json :settings, null: true
          end
        end

        class KeywordStore
          include CQL::ActiveRecord::Model(Int64)
          db_context schema: StoreDB, table: :store_users
          property settings : JSON::Any?
          store_accessor :settings, theme : String?
        end

        KeywordStore.create!(theme: "dark")
        CRYSTAL
    ].each do |source, message|
      success, _output, error = Snippets.compile(%(require "./src/cql"\n) + source)
      success.should be_false
      error.should contain(message)
    end
  end
end
