require "../spec_helper"

# `create_or_find_by` on a real PostgreSQL (DATABASE_URL): a duplicate aborts a transaction there unless it ran
# in a savepoint, so the enclosing transaction must stay usable. Pending without a server.

FinderLiveDB = CQL::Schema.define(
  :finder_live,
  adapter: postgres_available? ? CQL::Adapter::Postgres : CQL::Adapter::SQLite,
  uri: postgres_available? ? postgres_database_url : spec_sqlite_uri("finder_live_fallback.db")
) do
  table :finder_live_tags do
    primary :id, Int64, auto_increment: true
    text :name, unique: true
    text :category, default: "general"
  end
end

class FinderLiveTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: FinderLiveDB, table: :finder_live_tags

  property name : String = ""
  property category : String = "general"

  def initialize(@name = "", @category = "general")
  end
end

describe "create_or_find_by on a live PostgreSQL" do
  it "reads the existing row and keeps the enclosing transaction usable" do
    require_postgres!
    FinderLiveDB.exec("DROP TABLE IF EXISTS finder_live_tags")
    FinderLiveDB.finder_live_tags.create!
    begin
      first = FinderLiveTag.create_with(category: "first").create_or_find_by(name: "a")
      FinderLiveDB.transaction do
        found = FinderLiveTag.create_with(category: "second").create_or_find_by(name: "a")
        {found.id, found.category}.should eq({first.id, "first"})
        FinderLiveTag.create_or_find_by(name: "b").persisted?.should be_true
      end
      FinderLiveTag.order_by(name: :asc).map(&.name).should eq(["a", "b"])
    ensure
      FinderLiveDB.finder_live_tags.drop!
    end
  end
end
