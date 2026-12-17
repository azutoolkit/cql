require "../spec_helper"
require "../../src/cql/decimal"

# Grouped aggregates on a real PostgreSQL (DATABASE_URL): its SUM of an integer is a bigint and its AVG a numeric,
# so the value types differ from SQLite's. Pending without a server.

CalcLiveDB = CQL::Schema.define(
  :calc_live,
  adapter: postgres_available? ? CQL::Adapter::Postgres : CQL::Adapter::SQLite,
  uri: postgres_available? ? postgres_database_url : spec_sqlite_uri("calc_live_fallback.db")
) do
  table :calc_live_orders do
    primary :id, Int64, auto_increment: true
    text :status
    integer :year
    integer :total, null: true
  end
end

class CalcLiveOrder
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CalcLiveDB, table: :calc_live_orders

  property status : String = ""
  property year : Int32 = 2026
  property total : Int32? = nil

  def initialize(@status = "", @year = 2026, @total = nil)
  end
end

describe "grouped aggregates and update_counters on a live PostgreSQL" do
  it "reads keys and values with PostgreSQL's types" do
    require_postgres!
    CalcLiveDB.exec("DROP TABLE IF EXISTS calc_live_orders")
    CalcLiveDB.calc_live_orders.create!
    begin
      [{"paid", 2025, 10}, {"paid", 2026, 31}, {"open", 2026, nil}].each { |status, year, total| CalcLiveOrder.new(status, year, total).save! }
      by_status = CalcLiveOrder.group(:status).order_by(status: :asc)
      by_status.grouped_count(keys: String).should eq({"open" => 1_i64, "paid" => 2_i64})
      by_status.grouped_sum(:total, keys: String, as: Int64).should eq({"open" => nil, "paid" => 41_i64})
      by_status.grouped_maximum(:total, keys: String, as: Int32).should eq({"open" => nil, "paid" => 31})
      by_status.grouped_average(:total, keys: String, as: BigDecimal).should eq({"open" => nil, "paid" => BigDecimal.new("20.5")})
      CalcLiveOrder.where(status: "open").update_counters(total: 3, year: -1).should eq(1)
      CalcLiveOrder.find_by!(status: "open").try { |order| {order.total, order.year} }.should eq({3, 2025})
      CalcLiveOrder.where(status: "open").update_all(year: 2026)
      CalcLiveOrder.group(:status, :year).order_by(status: :asc, year: :asc).grouped_count(keys: Tuple(String, Int32)).keys
        .should eq([{"open", 2026}, {"paid", 2025}, {"paid", 2026}])
    ensure
      CalcLiveDB.calc_live_orders.drop!
    end
  end
end
