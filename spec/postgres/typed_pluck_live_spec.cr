require "../spec_helper"
require "../support/native_database"
require "../../src/cql/decimal"

# Typed pluck against a real PostgreSQL (DATABASE_URL), where UUIDs and decimals arrive as native values;
# pending without a server. Each read runs on both drivers: the pg shard and CQL's native engine.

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
      second = PluckLiveItem.new("b").tap(&.save!)
      rows = PluckLiveItem.order_by(title: :asc).pluck { {id, title, rank, price, seen_at} }
      typeof(rows).should eq(Array(Tuple(UUID, String, Int32?, BigDecimal, Time)))
      expected = [{first.id.not_nil!, "a", 2, BigDecimal.new("10.25"), Time.utc(2026, 5, 6, 7, 8, 9)},
                  {second.id.not_nil!, "b", nil, BigDecimal.new(0), Time.utc(2026, 5, 6, 7, 8, 9)}]
      rows.should eq(expected)
      PluckLiveItem.where(title: "b").pick { rank }.should be_nil
      open_native(postgres_database_url) do |native|
        PluckLiveItem.on(native).order_by(title: :asc).pluck { {id, title, rank, price, seen_at} }.should eq(expected)
        PluckLiveItem.on(native).where(title: "b").pick { rank }.should be_nil
        PluckLiveItem.on(native).where(title: "a").pick { price }.should eq(BigDecimal.new("10.25"))
      end
    ensure
      PluckLiveDB.exec("DROP TABLE IF EXISTS pluck_live_items")
    end
  end

  it "reads a jsonb value, which PostgreSQL drivers hand over as a parser or a document" do
    require_postgres!
    sql = %(SELECT '{"k": 1}'::jsonb, NULL::jsonb)
    read = ->(row : DB::ResultSet) do
      CQL::DSL.read(row, JSON::Any).should eq(JSON.parse(%({"k": 1})))
      CQL::DSL.read(row, JSON::Any | Nil).should be_nil
    end
    PluckLiveDB.with_connection { |connection| connection.query_one(sql) { |row| read.call(row) } }
    open_native(postgres_database_url) { |native| native.query_one(sql) { |row| read.call(row) } }
  end
end
