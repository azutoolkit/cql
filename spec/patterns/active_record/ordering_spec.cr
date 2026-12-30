require "./spec_helper"

OrderingDB = CQL::Schema.define(:ordering_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("ordering.db")) do
  table :ordering_tasks do
    primary :id, Int64
    text :title
    text :status
    integer :score, null: true
  end
end

class OrderingTask
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: OrderingDB, table: :ordering_tasks

  property title : String = ""
  property status : String = "draft"
  property score : Int32? = nil

  def initialize(@title = "", @status = "draft", @score = nil)
  end
end

private def titles(relation) : Array(String)
  relation.map(&.title)
end

private def sql_on(adapter : CQL::Adapter, relation) : {String, Array(DB::Any)}
  relation.query.to_sql(Expression::Generator.new(adapter))
end

describe "NULLS FIRST / LAST and in_order_of" do
  before_each do
    OrderingDB.ordering_tasks.create!
    [{"a", "live", 3}, {"b", "draft", nil}, {"c", "review", 1}, {"d", "archived", nil}, {"e", "live", 2}].each do |title, status, score|
      OrderingTask.new(title, status, score).save!
    end
  end

  after_each { OrderingDB.ordering_tasks.drop! }

  describe "order with the direction as text" do
    it "sorts as the symbol does" do
      titles(OrderingTask.query.order(title: "desc")).should eq(["e", "d", "c", "b", "a"])
      titles(OrderingTask.query.order(title: "asc").reorder(title: "DESC")).should eq(["e", "d", "c", "b", "a"])
      OrderingDB.query.from(:ordering_tasks).select(:title).order(score: "desc_nulls_last", title: "asc").to_sql.should eq({
        "SELECT ordering_tasks.title FROM ordering_tasks ORDER BY ordering_tasks.score DESC NULLS LAST, ordering_tasks.title ASC",
        [] of DB::Any,
      })
    end

    it "refuses any other text" do
      expect_raises(ArgumentError, "Unknown order") { OrderingDB.query.from(:ordering_tasks).order(title: "descending") }
      expect_raises(ArgumentError, "Unknown order") { OrderingTask.query.order(title: "desc; --") }
    end
  end

  describe "nulls placement" do
    it "renders NULLS FIRST / LAST, and an IS NULL term on MySQL" do
      relation = OrderingTask.order_by(score: :desc_nulls_last)
      relation.query.to_sql.should eq({"SELECT ordering_tasks.id, ordering_tasks.title, ordering_tasks.status, ordering_tasks.score FROM ordering_tasks ORDER BY ordering_tasks.score DESC NULLS LAST", [] of DB::Any})
      sql_on(CQL::Adapter::Postgres, OrderingTask.order_by(score: :asc_nulls_first))[0].should end_with(
        "ORDER BY ordering_tasks.score ASC NULLS FIRST")
      sql_on(CQL::Adapter::MySql, OrderingTask.order_by(score: :desc_nulls_last))[0].should end_with(
        "ORDER BY ordering_tasks.score IS NULL ASC, ordering_tasks.score DESC")
      sql_on(CQL::Adapter::MySql, OrderingTask.order_by(score: :asc_nulls_first))[0].should end_with(
        "ORDER BY ordering_tasks.score IS NULL DESC, ordering_tasks.score ASC")
      sql_on(CQL::Adapter::MySql, OrderingTask.order_by(score: :asc))[0].should end_with("ORDER BY ordering_tasks.score ASC")
    end

    it "sorts the NULLs where asked" do
      titles(OrderingTask.order_by(score: :desc_nulls_last, title: :asc)).should eq(["a", "e", "c", "b", "d"])
      titles(OrderingTask.order_by(score: :asc_nulls_first, title: :asc)).should eq(["b", "d", "c", "e", "a"])
      titles(OrderingTask.query.tap(&.query.order(score: :asc_nulls_last, title: :asc))).should eq(["c", "e", "a", "b", "d"])
    end

    it "moves the NULLs to the other end when reversed" do
      relation = OrderingTask.order_by(score: :desc_nulls_last, title: :asc)
      relation.query.clone.reverse_order.to_sql[0].should end_with("ORDER BY ordering_tasks.score ASC NULLS FIRST, ordering_tasks.title DESC")
      relation.last.try(&.title).should eq("d")
    end

    it "refuses an unknown order" do
      expect_raises(ArgumentError, "Unknown order \"sideways\"") { OrderingTask.order_by(score: :sideways) }
      expect_raises(ArgumentError, "Unknown order \"desc_nulls_middle\"") { OrderingTask.order_by(score: :desc_nulls_middle) }
      expect_raises(ArgumentError) { OrderingTask.order_by(score: :asc_nulls_) }
    end

    it "orders a window function the same way" do
      query = OrderingDB.query.from(:ordering_tasks).select(:title)
        .window(:row_number, as: :rank, order_by: {score: :desc_nulls_last})
      query.to_sql[0].should contain("ORDER BY ordering_tasks.score DESC NULLS LAST")
      query.to_sql(Expression::Generator.new(CQL::Adapter::MySql))[0].should contain(
        "ORDER BY ordering_tasks.score IS NULL ASC, ordering_tasks.score DESC")
    end
  end

  describe "in_order_of" do
    it "never matches a nil in the list" do
      OrderingTask.in_order_of(:status, ["live", nil]).to_sql.should_not contain("IS NULL")
      OrderingTask.in_order_of(:status, [nil] of String?).to_sql.should contain("1 = 0")
      OrderingTask.in_order_of(:status, [nil]).to_sql.should contain("1 = 0")
    end

    it "orders by the values' positions, binds them and keeps only those rows" do
      relation = OrderingTask.in_order_of(:status, ["review", "live"]).order_by(title: :asc)
      relation.query.to_sql.should eq({
        "SELECT ordering_tasks.id, ordering_tasks.title, ordering_tasks.status, ordering_tasks.score FROM ordering_tasks WHERE ordering_tasks.status IN (?, ?) " \
        "ORDER BY CASE ordering_tasks.status WHEN ? THEN 0 WHEN ? THEN 1 ELSE 2 END ASC, ordering_tasks.title ASC",
        ["review", "live", "review", "live"] of DB::Any,
      })
      titles(relation).should eq(["c", "a", "e"])
    end

    it "keeps the other rows last without the filter" do
      titles(OrderingTask.in_order_of(:status, ["live", "draft"], filter: false).order_by(title: :asc)).should eq(["a", "e", "b", "c", "d"])
    end

    it "numbers its placeholders after the WHERE ones on PostgreSQL" do
      relation = OrderingTask.where(title: "a").in_order_of(:status, ["live"], filter: false)
      sql_on(CQL::Adapter::Postgres, relation).should eq({
        "SELECT ordering_tasks.id, ordering_tasks.title, ordering_tasks.status, ordering_tasks.score FROM ordering_tasks WHERE ordering_tasks.title = $1 " \
        "ORDER BY CASE ordering_tasks.status WHEN $2 THEN 0 ELSE 1 END ASC",
        ["a", "live"] of DB::Any,
      })
    end

    it "numbers the CASE values before LIMIT and OFFSET, and after them in last" do
      relation = OrderingTask.where(title: "a").in_order_of(:status, ["live"], filter: false).limit(2).offset(1)
      sql_on(CQL::Adapter::Postgres, relation).should eq({
        "SELECT ordering_tasks.id, ordering_tasks.title, ordering_tasks.status, ordering_tasks.score FROM ordering_tasks " \
        "WHERE ordering_tasks.title = $1 ORDER BY CASE ordering_tasks.status WHEN $2 THEN 0 ELSE 1 END ASC LIMIT $3 OFFSET $4",
        ["a", "live", 2_i64, 1_i64] of DB::Any,
      })
      OrderingTask.in_order_of(:status, ["review", "live"], filter: false).order_by(title: :asc).last.try(&.title).should eq("d")
    end

    it "puts the unlisted rows first when reversed without the filter" do
      titles(OrderingTask.in_order_of(:status, ["live"], filter: false).order_by(title: :asc).reverse_order).should eq(["d", "c", "b", "e", "a"])
    end

    it "keeps its order through merge and is replaced by a later order on the same column" do
      merged = OrderingTask.where(status: ["live", "review"]).merge(OrderingTask.in_order_of(:status, ["review", "live"], filter: false))
      titles(merged.order_by(title: :asc)).should eq(["c", "a", "e"])
      titles(OrderingTask.in_order_of(:status, ["review", "live"]).order_by(status: :asc, title: :asc)).should eq(["a", "e", "c"])
    end

    it "refuses NULL placement together with a value list" do
      expect_raises(ArgumentError, "cannot also place NULLs") do
        Expression::Ordering.new(nulls: Expression::NullsOrder::Last, values: ["a"] of DB::Any)
      end
    end

    it "reverses with the rest of the order" do
      titles(OrderingTask.in_order_of(:status, ["review", "live"]).order_by(title: :asc).reverse_order).should eq(["e", "a", "c"])
    end

    it "gives nothing, or no change, for no values" do
      OrderingTask.in_order_of(:status, [] of String).count.should eq(0)
      OrderingTask.in_order_of(:status, [] of String, filter: false).count.should eq(5)
      expect_raises(ArgumentError, "at least one value") { OrderingDB.query.from(:ordering_tasks).in_order_of(:status, [] of String) }
    end

    it "is offered on CQL::Query" do
      OrderingDB.query.from(:ordering_tasks).select(:title).in_order_of(:score, [1, 3]).to_sql.should eq({
        "SELECT ordering_tasks.title FROM ordering_tasks ORDER BY CASE ordering_tasks.score WHEN ? THEN 0 WHEN ? THEN 1 ELSE 2 END ASC",
        [1, 3] of DB::Any,
      })
    end
  end
end
