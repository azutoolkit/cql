require "./spec_helper"

CalcDB = CQL::Schema.define(:calc_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("calculations.db")) do
  table :calc_orders do
    primary :id, Int64
    text :status
    integer :year
    integer :total, null: true
  end
end

class CalcOrder
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CalcDB, table: :calc_orders

  property status : String = ""
  property year : Int32 = 2026
  property total : Int32? = nil

  def initialize(@status = "", @year = 2026, @total = nil)
  end
end

class CalcRecentOrder
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CalcDB, table: :calc_orders

  property status : String = ""
  property year : Int32 = 2026
  property total : Int32? = nil

  default_scope { order_by(id: :desc) }
end

private def grouped_sql(&) : String
  events = [] of CQL::Telemetry::QueryEvent
  CQL::Telemetry.subscribe("calculations") { |event| events << event }
  begin
    yield
  ensure
    CQL::Telemetry.reset!
  end
  events.last.sql
end

describe "grouped aggregates and calculate" do
  before_each do
    CalcDB.calc_orders.create!
    [{"paid", 2025, 10}, {"paid", 2026, 30}, {"open", 2026, nil}, {"open", 2026, 5}, {"void", 2025, nil}].each do |status, year, total|
      CalcOrder.new(status, year, total).save!
    end
  end

  after_each { CalcDB.calc_orders.drop! }

  it "counts each group, keyed by the group's value, in the relation's order" do
    CalcOrder.group(:status).order_by(status: :asc).grouped_count.should eq({"open" => 2, "paid" => 2, "void" => 1} of DB::Any => Int64)
    CalcOrder.group(:status).grouped_count(:total, keys: String).should eq({"open" => 1, "paid" => 2, "void" => 0})
    CalcOrder.where(year: 2026).group(:status).order_by(status: :desc).grouped_count(keys: String).keys.should eq(["paid", "open"])
  end

  it "renders the group columns, then the aggregate, with the relation's where, group and having" do
    relation = CalcOrder.where(year: 2026).group(:status).having { count(:id) > 0 }
    grouped_sql { relation.grouped_sum(:total, keys: String) }.should eq(
      "SELECT calc_orders.status, SUM(calc_orders.total) FROM calc_orders WHERE calc_orders.year = ? " \
      "GROUP BY calc_orders.status HAVING COUNT(calc_orders.id) > ?")
  end

  it "leaves out an order on a column that is not grouped, such as a default_scope's" do
    grouped_sql { CalcRecentOrder.group(:status).grouped_count(keys: String) }.should_not contain("ORDER BY")
    grouped_sql { CalcRecentOrder.group(:status).order_by(status: :asc).grouped_count(keys: String) }.should end_with(
      "GROUP BY calc_orders.status ORDER BY calc_orders.status ASC")
  end

  it "answers an empty Hash for none, in either order, and reads inside a transaction" do
    CalcOrder.group(:status).none.grouped_count.should be_empty
    CalcOrder.none.group(:status).grouped_sum(:total).should be_empty
    CalcDB.transaction do
      CalcOrder.new("void", 2026, 1).save!
      CalcOrder.group(:status).grouped_count(keys: String)["void"].should eq(2)
    end
  end

  it "reads a NULL group value with a nilable key type" do
    CalcOrder.group(:total).grouped_count(keys: Int64?).should eq({nil => 2_i64, 10_i64 => 1_i64, 30_i64 => 1_i64, 5_i64 => 1_i64})
  end

  it "sums, takes the minimum, maximum and average per group, nil for a group of NULLs" do
    by_status = CalcOrder.group(:status).order_by(status: :asc)
    by_status.grouped_sum(:total, keys: String).should eq({"open" => 5_i64, "paid" => 40_i64, "void" => nil})
    by_status.grouped_minimum(:total, keys: String).should eq({"open" => 5_i64, "paid" => 10_i64, "void" => nil})
    by_status.grouped_maximum(:total, keys: String, as: Int64).should eq({"open" => 5_i64, "paid" => 30_i64, "void" => nil})
    by_status.grouped_average(:total, keys: String, as: Float64).should eq({"open" => 5.0, "paid" => 20.0, "void" => nil})
  end

  it "keys several group columns by a tuple" do
    CalcOrder.group(:status, :year).order_by(status: :asc, year: :asc).grouped_count(keys: Tuple(String, Int64)).should eq({
      {"open", 2026_i64} => 2_i64, {"paid", 2025_i64} => 1_i64, {"paid", 2026_i64} => 1_i64, {"void", 2025_i64} => 1_i64,
    })
  end

  it "applies where, having, limit, and replaces a select or distinct" do
    CalcOrder.where(year: 2026).group(:status).grouped_count(keys: String).should eq({"open" => 2, "paid" => 1})
    CalcOrder.group(:status).having { count(:id) > 1 }.order_by(status: :asc).grouped_count(keys: String).should eq({"open" => 2, "paid" => 2})
    CalcOrder.group(:status).order_by(status: :asc).limit(1).grouped_count(keys: String).should eq({"open" => 2})
    CalcOrder.select(:id).distinct.group(:status).order_by(status: :asc).grouped_count(keys: String).size.should eq(3)
  end

  it "refuses an ungrouped relation and a key that does not fit the group" do
    expect_raises(ArgumentError, "call group(...) first") { CalcOrder.query.grouped_count }
    expect_raises(ArgumentError, "groups by 2 columns") { CalcOrder.group(:status, :year).grouped_count(keys: String) }
    expect_raises(ArgumentError, "groups by 1 columns") { CalcOrder.group(:status).grouped_count(keys: Tuple(String, Int64)) }
  end

  it "calculates by name" do
    CalcOrder.calculate(:count).should eq(5)
    CalcOrder.calculate(:count, :total).should eq(3)
    CalcOrder.calculate(:sum, :total).should eq(45)
    CalcOrder.where(status: "paid").calculate(:minimum, :total).should eq(10)
    CalcOrder.calculate(:maximum, :total).should eq(30)
    CalcOrder.calculate(:average, :total).should eq(15.0)
    expect_raises(ArgumentError, "Unknown calculation :median") { CalcOrder.calculate(:median, :total) }
    expect_raises(ArgumentError, "sum needs a column") { CalcOrder.calculate(:sum) }
    expect_raises(ArgumentError, "use grouped_count") { CalcOrder.group(:status).calculate(:sum, :total) }
  end
end
