require "../spec_helper"
require "../../src/cql/decimal"

# Typed pluck against a real PostgreSQL (DATABASE_URL), where UUIDs and decimals arrive as native values;
# pending without a server.

PluckLiveDB = CQL::Schema.define(
  :pluck_live,
  adapter: postgres_available? ? CQL::Adapter::Postgres : CQL::Adapter::SQLite,
  uri: postgres_available? ? postgres_database_url : spec_sqlite_uri("pluck_live_fallback.db")
) do
  table :pluck_live_items do
    primary :id, UUID
    text :title
    integer :rank, null: true
    decimal :price, precision: 10, scale: 2
    timestamp :seen_at
  end
end

class PluckLiveItem
  include CQL::ActiveRecord::Model(UUID)
  db_context schema: PluckLiveDB, table: :pluck_live_items

  property title : String = ""
  property rank : Int32?
  property price : BigDecimal = BigDecimal.new(0)
  property seen_at : Time = Time.utc(2026, 5, 6, 7, 8, 9)

  def initialize(@title = "", @rank = nil, @price = BigDecimal.new(0))
  end
end

describe "typed pluck on a live PostgreSQL" do
  it "reads native UUIDs, decimals, times and NULLs" do
    require_postgres!
    PluckLiveDB.exec("DROP TABLE IF EXISTS pluck_live_items")
    PluckLiveDB.pluck_live_items.create!
    begin
      first = PluckLiveItem.new("a", 2, BigDecimal.new("10.25")).tap(&.save!)
      PluckLiveItem.new("b").save!
      rows = PluckLiveItem.order_by(title: :asc).pluck { {id, title, rank, price, seen_at} }
      typeof(rows).should eq(Array(Tuple(UUID, String, Int32?, BigDecimal, Time)))
      rows.first.should eq({first.id.not_nil!, "a", 2, BigDecimal.new("10.25"), Time.utc(2026, 5, 6, 7, 8, 9)})
      rows.last[2].should be_nil
      PluckLiveItem.where(title: "b").pick { rank }.should be_nil
    ensure
      PluckLiveDB.exec("DROP TABLE IF EXISTS pluck_live_items")
    end
  end

  it "reads a jsonb value, which PostgreSQL drivers hand over as a parser or a document" do
    require_postgres!
    PluckLiveDB.with_connection do |connection|
      connection.query_one(%(SELECT '{"k": 1}'::jsonb, NULL::jsonb)) do |row|
        CQL::DSL.read(row, JSON::Any).should eq(JSON.parse(%({"k": 1})))
        CQL::DSL.read(row, JSON::Any | Nil).should be_nil
      end
    end
  end
end
