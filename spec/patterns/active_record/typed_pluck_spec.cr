require "./spec_helper"
require "../../../src/cql/decimal"

TypedPluckDB = CQL::Schema.define(:typed_pluck_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("typed_pluck.db")) do
  table :pluck_authors do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :pluck_items do
    primary :id, Int64, auto_increment: true
    bigint :author_id, null: true
    text :title
    text :nickname, null: true
    integer :rank, null: true
    boolean :active
    double :score
    timestamp :seen_at
    decimal :price, precision: 10, scale: 2
  end

  table :pluck_badges do
    primary :id, UUID
    text :name
  end
end

class PluckAuthor
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TypedPluckDB, table: :pluck_authors

  property name : String = ""
  has_many :items, PluckItem, foreign_key: :author_id

  def initialize(@name = "")
  end
end

class PluckItem
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TypedPluckDB, table: :pluck_items

  property author_id : Int64?
  property title : String = ""
  property nickname : String?
  property rank : Int32?
  property active : Bool = true
  property score : Float64 = 0.0
  property seen_at : Time = Time.utc(2026, 1, 2, 3, 4, 5)
  property price : BigDecimal = BigDecimal.new(0)
  belongs_to :author, PluckAuthor

  def initialize(@title = "", @nickname = nil, @rank = nil, @author_id = nil)
  end
end

class PluckBadge
  include CQL::ActiveRecord::Model(UUID)
  db_context schema: TypedPluckDB, table: :pluck_badges

  property name : String = ""

  def initialize(@name = "")
  end
end

describe "typed pluck and pick" do
  before_each do
    TypedPluckDB.pluck_authors.create!
    TypedPluckDB.pluck_items.create!
    TypedPluckDB.pluck_badges.create!
    author = PluckAuthor.new("Ann").tap(&.save!)
    first = PluckItem.new("a", "aa", 3, author.id)
    first.price = BigDecimal.new("12.34")
    first.save!
    inactive = PluckItem.new("b")
    inactive.active = false
    inactive.save!
  end

  after_each do
    TypedPluckDB.pluck_authors.drop!
    TypedPluckDB.pluck_items.drop!
    TypedPluckDB.pluck_badges.drop!
  end

  it "types one column as Array(V) and a tuple as Array of tuples, nullable properties as V?" do
    titles = PluckItem.order_by(id: :asc).pluck { title }
    typeof(titles).should eq(Array(String))
    titles.should eq(%w[a b])

    rows = PluckItem.order_by(id: :asc).pluck { {id, nickname, rank} }
    typeof(rows).should eq(Array({Int64, String?, Int32?}))
    rows.map { |row| {row[1], row[2]} }.should eq([{"aa", 3}, {nil, nil}])
  end

  it "reads every scalar type as a model reads it" do
    row = PluckItem.where(title: "a").pick { {active, score, seen_at, price} }.not_nil!
    typeof(row).should eq(Tuple(Bool, Float64, Time, BigDecimal))
    row[0].should be_true
    row[2].should eq(Time.utc(2026, 1, 2, 3, 4, 5))
    row[3].should eq(BigDecimal.new("12.34"))
    PluckItem.where(title: "b").pick { rank }.should be_nil

    badge = PluckBadge.new("x").tap(&.save!)
    ids = PluckBadge.pluck { id }
    typeof(ids).should eq(Array(UUID))
    ids.should eq([badge.id.not_nil!])
  end

  it "keeps the relation's conditions, order, limit and joins, and selects only the named columns" do
    sqls = [] of String
    CQL::Telemetry.subscribe("typed-pluck") { |event| sqls << event.sql }
    begin
      PluckItem.where(active: true).order_by(id: :desc).limit(1).pluck { title }.should eq(%w[a])
      PluckItem.joins(:author).pluck { {title, author.name} }.should eq([{"a", "Ann"}])
    ensure
      CQL::Telemetry.unsubscribe("typed-pluck")
    end
    sqls.first.should start_with("SELECT pluck_items.title AS pluck_0 FROM pluck_items WHERE")
    sqls.last.should contain("pluck_authors.name AS pluck_1")
  end

  it "picks the first row or nil, and reads nothing for none" do
    PluckItem.order_by(id: :desc).pick { {title, rank} }.should eq({"b", nil})
    PluckItem.where(title: "zzz").pick { title }.should be_nil
    PluckItem.none.pluck { title }.should be_empty
  end

  it "reads a left_joins column marked nullable as V?, and names the fix when one is not" do
    rows = PluckItem.order_by(id: :asc).left_joins(:author).pluck { {title, author.name.nullable} }
    typeof(rows).should eq(Array(Tuple(String, String?)))
    rows.should eq([{"a", "Ann"}, {"b", nil}])
    expect_raises(DB::Error, "if it comes from a left_joins association, mark the column `.nullable`") do
      PluckItem.left_joins(:author).pluck { author.name }
    end
  end

  it "keeps a tighter limit in pick, DISTINCT in pluck, and replaces an earlier select" do
    PluckItem.limit(0).pick { title }.should be_nil
    PluckItem.where(title: "b").distinct.pluck { active }.should eq([false])
    PluckItem.where(title: "a").select(:id).pluck { title }.should eq(%w[a])
    sql = nil
    CQL::Telemetry.subscribe("typed-pluck-sql") { |event| sql = event.sql }
    begin
      PluckItem.order_by(id: :asc).pluck { {id, nickname} }
    ensure
      CQL::Telemetry.unsubscribe("typed-pluck-sql")
    end
    sql.should eq("SELECT pluck_items.id AS pluck_0, pluck_items.nickname AS pluck_1 FROM pluck_items ORDER BY pluck_items.id ASC")
  end

  it "gives nullable properties nullable column classes that keep the typed where predicates" do
    PluckItem.cql_columns.rank.should be_a(CQL::DSL::NullableCol(Int32))
    PluckItem.cql_columns.nickname.should be_a(CQL::DSL::NullableTextCol)
    PluckItem.cql_columns.title.is_a?(CQL::DSL::Nullable).should be_false
    PluckItem.cql_columns.id.is_a?(CQL::DSL::Nullable).should be_false # the primary key is never NULL
    PluckItem.where { rank > 1 }.pluck { title }.should eq(%w[a])
    PluckItem.where { rank == nil }.pluck { title }.should eq(%w[b])
    PluckItem.where { nickname.like("a%") }.pluck { title }.should eq(%w[a])
  end

  it "reads JSON text as a document" do
    TypedPluckDB.with_connection do |connection|
      connection.query_one(%(SELECT '{"k": 1}', NULL)) do |row|
        CQL::DSL.read(row, JSON::Any).should eq(JSON.parse(%({"k": 1})))
        CQL::DSL.read(row, JSON::Any | Nil).should be_nil
      end
    end
  end

  it "is offered on the model class, a relation and a bound model" do
    PluckItem.order_by(id: :asc).pluck { title }.should eq(%w[a b])
    PluckItem.query.pick { title }.should_not be_nil
    TypedPluckDB.transaction do |tx|
      PluckItem.on(tx.connection).pluck { title }.sort.should eq(%w[a b])
      PluckItem.on(tx.connection).pick { title }.should_not be_nil
    end
  end

  it "refuses a block that does not return columns, when compiled" do
    success, _, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      PluckCheckDB = CQL::Schema.define(:pluck_check, adapter: CQL::Adapter::SQLite, uri: "sqlite3://:memory:") do
        table :pluck_checks do
          primary :id, Int64, auto_increment: true
          text :title
        end
      end

      class PluckCheck
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: PluckCheckDB, table: :pluck_checks

        property title : String = ""
      end

      PluckCheck.pluck { {title, 1} }
      CRYSTAL

    success.should be_false
    error.should contain("CQL pluck: the block must return a column of PluckCheck or a tuple of them")
  end
end
