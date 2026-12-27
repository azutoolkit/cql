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

  table :calc_live_payments do
    primary :id, Int64, auto_increment: true
    text :status
    bigint :cents
    bigint :fee, null: true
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

class CalcLivePayment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CalcLiveDB, table: :calc_live_payments

  property status : String = ""
  property cents : Int64 = 0_i64
  property fee : Int64?

  def initialize(@status = "", @cents = 0_i64, @fee = nil)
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

  # PostgreSQL's SUM of a bigint and AVG of any integer are numeric, which neither Int64 nor Float64 reads.
  it "reads sums and averages of bigint columns as plain numbers" do
    require_postgres!
    CalcLiveDB.exec("DROP TABLE IF EXISTS calc_live_payments")
    CalcLiveDB.calc_live_payments.create!
    begin
      [{"paid", 5_000_000_000}, {"paid", 6_i64}, {"open", 1_i64}].each { |status, cents| CalcLivePayment.new(status, cents).save! }
      payments = CalcLivePayment.where(status: "paid")
      payments.sum(:cents).should eq(5_000_000_006)
      payments.sum(:cents, as: Int64).should eq(5_000_000_006)
      payments.sum(:cents, as: BigDecimal).should eq(BigDecimal.new("5000000006"))
      payments.avg(:cents).should eq(2_500_000_003.0)
      payments.average(:cents).should eq(2_500_000_003.0)
      payments.avg(:cents, as: Float64).should eq(2_500_000_003.0)
      payments.avg(:cents, as: BigDecimal).should eq(BigDecimal.new("2500000003"))
      payments.sum_async(:cents).await.should eq(5_000_000_006)
      payments.calculate(:sum, :cents).should eq(5_000_000_006)
      payments.sum(:fee).should eq(0)
      payments.sum(:fee, as: Int64).should be_nil
      payments.avg(:fee).should eq(0.0)
      by_status = CalcLivePayment.group(:status)
      by_status.grouped_sum(:cents, keys: String).should eq({"open" => 1_i64, "paid" => 5_000_000_006})
      by_status.grouped_sum(:cents, keys: String, as: Int64).should eq({"open" => 1_i64, "paid" => 5_000_000_006})
      by_status.grouped_average(:cents, keys: String, as: Float64).should eq({"open" => 1.0, "paid" => 2_500_000_003.0})
      by_status.grouped_sum(:cents, keys: String, as: BigDecimal)["paid"].should eq(BigDecimal.new("5000000006"))
      CalcLivePayment.new("paid", Int64::MAX).save!
      expect_raises(Exception, "out of range") { payments.sum(:cents) } # an error, never a wrapped number
      payments.sum(:cents, as: BigDecimal).should eq(BigDecimal.new("9223372041854775813"))
    ensure
      CalcLiveDB.calc_live_payments.drop!
    end
  end
end
