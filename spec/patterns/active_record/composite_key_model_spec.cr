require "./spec_helper"

# A model over a table whose primary key is several columns: `Model({Int64, Int32})` and
# `db_context ..., primary_key: [:order_id, :line]`. The key columns are ordinary properties; `id` is the tuple of
# the row's key once the record has a row.

CompositeDB = CQL::Schema.define(:composite_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("composite_models.db")) do
  table :cp_order_lines do
    bigint :order_id
    integer :line
    text :sku
    integer :quantity, default: 1
    timestamp :touched_at, null: true
    primary_key [:order_id, :line]
  end

  table :cp_versioned_lines do
    bigint :order_id
    integer :line
    text :sku
    integer :lock_version, default: 1
    timestamp :deleted_at, null: true
    primary_key [:order_id, :line]
  end

  table :cp_notes do
    primary :id, Int64
    text :body
  end
end

class CpVersionedLine
  include CQL::ActiveRecord::Model({Int64, Int32})
  include CQL::ActiveRecord::SoftDeletable
  include CQL::ActiveRecord::OptimisticLocking
  db_context schema: CompositeDB, table: :cp_versioned_lines, primary_key: [:order_id, :line]
  optimistic_locking

  property order_id : Int64 = 0_i64
  property line : Int32 = 0
  property sku : String = ""
  property lock_version : Int32 = 1
  property deleted_at : Time?

  def initialize(@order_id : Int64 = 0_i64, @line : Int32 = 0, @sku : String = "")
  end
end

# A one-column Int64 key, to show an Int32 id still reaches it through a binding
class CpNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CompositeDB, table: :cp_notes

  property body : String = ""

  def initialize(@body : String = "")
  end
end

class CpOrderLine
  include CQL::ActiveRecord::Model({Int64, Int32})
  db_context schema: CompositeDB, table: :cp_order_lines, primary_key: [:order_id, :line]

  property order_id : Int64 = 0_i64
  property line : Int32 = 0
  property sku : String = ""
  property quantity : Int32 = 1
  property touched_at : Time?

  validate :quantity, gt: 0

  def initialize(@order_id : Int64 = 0_i64, @line : Int32 = 0, @sku : String = "", @quantity : Int32 = 1)
  end
end

class CpAuditedLine
  include CQL::ActiveRecord::Model({Int64, Int32})
  db_context schema: CompositeDB, table: :cp_order_lines, primary_key: [:order_id, :line]

  class_getter destroyed = [] of {Int64, Int32}

  property order_id : Int64 = 0_i64
  property line : Int32 = 0
  property sku : String = ""
  property quantity : Int32 = 1
  property touched_at : Time?

  after_destroy :remember

  def initialize(@order_id : Int64 = 0_i64, @line : Int32 = 0, @sku : String = "", @quantity : Int32 = 1)
  end

  private def remember : Bool
    @@destroyed << primary_key_value
    true
  end
end

struct CpLineCopy
  include CQL::ActiveRecord::Model({Int64, Int32})
  db_context schema: CompositeDB, table: :cp_order_lines, primary_key: [:order_id, :line]

  property order_id : Int64 = 0_i64
  property line : Int32 = 0
  property sku : String = ""
  property quantity : Int32 = 1
  property touched_at : Time?

  def initialize(@order_id : Int64 = 0_i64, @line : Int32 = 0, @sku : String = "", @quantity : Int32 = 1)
  end
end

private def stored_skus : Array(String)
  CompositeDB.query.from(:cp_order_lines).select(:sku).order(:order_id, :line).all(String)
end

describe "a model with a composite primary key" do
  before_each do
    CompositeDB.cp_order_lines.create!
    CompositeDB.cp_versioned_lines.create!
    CompositeDB.cp_notes.create!
  end

  after_each do
    CompositeDB.cp_order_lines.drop!
    CompositeDB.cp_versioned_lines.drop!
    CompositeDB.cp_notes.drop!
  end

  it "names its key columns and gives the key as a tuple" do
    CpOrderLine.primary_key_columns.should eq([:order_id, :line])
    CpOrderLine.composite_primary_key?.should be_true
    line = CpOrderLine.new(7_i64, 2, "pen")
    line.primary_key_value.should eq({7_i64, 2})
    line.id.should be_nil
    line.new_record?.should be_true
    line.persisted?.should be_false
  end

  it "inserts with the key it was given, then updates and deletes that row only" do
    first = CpOrderLine.new(7_i64, 1, "pen").tap(&.save!)
    first.persisted?.should be_true
    first.id.should eq({7_i64, 1})
    CpOrderLine.new(7_i64, 2, "ink").save!
    CpOrderLine.new(8_i64, 1, "pad").save!

    first.sku = "PEN"
    first.save!
    stored_skus.should eq(["PEN", "ink", "pad"])

    first.update!(quantity: 3)
    CpOrderLine.find!({7_i64, 1}).quantity.should eq(3)
    CpOrderLine.find!({7_i64, 2}).quantity.should eq(1)

    first.delete!.should be_true
    stored_skus.should eq(["ink", "pad"])
    first.persisted?.should be_false
  end

  it "moves the row when a saved record's key values change" do
    line = CpOrderLine.new(7_i64, 1, "pen").tap(&.save!)
    CpOrderLine.new(7_i64, 2, "ink").save!
    line.line = 3
    line.save!
    line.id.should eq({7_i64, 3})
    CpOrderLine.find({7_i64, 1}).should be_nil
    CpOrderLine.find!({7_i64, 3}).sku.should eq("pen")
    CpOrderLine.count.should eq(2)
  end

  it "creates from attributes, which must include every key column" do
    CpOrderLine.create!(order_id: 5_i64, line: 1, sku: "kw").id.should eq({5_i64, 1})
    expect_raises(ArgumentError, "needs every primary key column, missing line") do
      CpOrderLine.create!({:order_id => 5_i64, :sku => "no line"} of Symbol => DB::Any)
    end
  end

  it "inserts many rows with insert_all, and pages in batches over every row" do
    CpOrderLine.insert_all([
      {:order_id => 1_i64, :line => 1, :sku => "a"} of Symbol => DB::Any,
      {:order_id => 1_i64, :line => 2, :sku => "b"} of Symbol => DB::Any,
      {:order_id => 2_i64, :line => 1, :sku => "c"} of Symbol => DB::Any,
    ])
    batches = [] of Array(String)
    CpOrderLine.query.find_in_batches(2) { |batch| batches << batch.map(&.sku) }
    batches.flatten.sort!.should eq(["a", "b", "c"])
    expect_raises(ArgumentError, "has a composite primary key: use primary_key_columns") { CpOrderLine.query.ids }
  end

  it "finds by the key tuple" do
    CpOrderLine.new(7_i64, 1, "pen").save!
    CpOrderLine.new(7_i64, 2, "ink").save!
    CpOrderLine.find({7_i64, 2}).try(&.sku).should eq("ink")
    CpOrderLine.find?({7_i64, 2}).try(&.sku).should eq("ink")
    CpOrderLine.find({2_i64, 7}).should be_nil
    expect_raises(DB::NoResultsError) { CpOrderLine.find!({9_i64, 9}) }
    CpOrderLine.where_primary_key({7_i64, 1}).exists?.should be_true
    CpOrderLine.where_primary_key({7_i64, 1}).all.map(&.sku).should eq(["pen"])
    CpOrderLine.where_primary_key([{7_i64, 2}, {7_i64, 1}]).order(:line).all.map(&.sku).should eq(["pen", "ink"])
    CpOrderLine.where_primary_key([] of {Int64, Int32}).all.should be_empty
    CpOrderLine.where(order_id: 7_i64).all.map(&.persisted?).should eq([true, true])
    CpOrderLine.find([{7_i64, 2}, {9_i64, 9}, {7_i64, 1}]).map(&.sku).should eq(["ink", "pen"])
    CpOrderLine.where(sku: "pen").find({7_i64, 1}, {7_i64, 2}).map(&.sku).should eq(["pen"])
    expect_raises(DB::NoResultsError, "No records found with order_id, line in {9, 9}") do
      CpOrderLine.find!([{7_i64, 1}, {9_i64, 9}])
    end
    expect_raises(ArgumentError, "has a composite primary key: page it with order and where") do
      CpOrderLine.after_cursor({7_i64, 1})
    end
  end

  it "updates and deletes many rows through a relation, refusing a change of a key column" do
    CpOrderLine.new(7_i64, 1, "pen").save!
    CpOrderLine.new(7_i64, 2, "ink").save!
    CpOrderLine.new(8_i64, 1, "pad").save!
    CpOrderLine.where(order_id: 7_i64).update_all(quantity: 4).should eq(2)
    CpOrderLine.where(quantity: 4).count.should eq(2)
    expect_raises(ArgumentError, "cannot change the primary key line") do
      CpOrderLine.where(order_id: 7_i64).update_all(line: 9)
    end
    CpOrderLine.where(order_id: 7_i64).update_counters(quantity: 1).should eq(2)
    CpOrderLine.find!({7_i64, 2}).quantity.should eq(5)
    CpOrderLine.order(:order_id, :line).limit(1).update_all(sku: "first").should eq(1)
    stored_skus.should eq(["first", "ink", "pad"])
    CpOrderLine.touch_all([{7_i64, 2}], :touched_at).should eq(1)
    CpOrderLine.where(order_id: 7_i64).order(:line).all.map(&.touched_at.nil?).should eq([true, false])
    CpOrderLine.delete_ids([{7_i64, 1}, {5_i64, 5}]).should eq(1)
    stored_skus.should eq(["ink", "pad"])
    CpOrderLine.where(order_id: 7_i64).delete_all.should eq(1)
    stored_skus.should eq(["pad"])

    CpAuditedLine.new(9_i64, 1, "a").save!
    CpAuditedLine.new(9_i64, 2, "b").save!
    CpAuditedLine.where(order_id: 9_i64).order(:line).delete_all(batch_size: 1).should eq(2)
    CpAuditedLine.destroyed.should eq([{9_i64, 1}, {9_i64, 2}])
    stored_skus.should eq(["pad"])
  end

  it "reloads, compares and hashes by the key" do
    line = CpOrderLine.new(7_i64, 1, "pen").tap(&.save!)
    copy = CpOrderLine.find!({7_i64, 1})
    copy.sku = "changed"
    copy.save!
    line.reload!.sku.should eq("changed")
    line.should eq(CpOrderLine.find!({7_i64, 1}))
    line.should_not eq(CpOrderLine.new(7_i64, 1, "pen")) # a new record compares as itself
    {line => true}.has_key?(copy).should be_true
  end

  it "refuses a second insert with the same key, and saves a struct record" do
    CpOrderLine.new(7_i64, 1, "pen").save!
    expect_raises(CQL::RecordNotUnique) { CpOrderLine.new(7_i64, 1, "dup").save! }

    copy = CpLineCopy.new(9_i64, 1, "struct")
    copy.save!.should be_true
    CpLineCopy.find!({9_i64, 1}).sku.should eq("struct")
  end

  it "is new again when its insert rolls back" do
    line = CpOrderLine.new(7_i64, 1, "pen")
    line.quantity = 0
    line.save.should be_false
    line.new_record?.should be_true

    line.quantity = 1
    CompositeDB.transaction do
      line.save!
      line.persisted?.should be_true
      raise DB::Rollback.new("undo")
    end
    line.new_record?.should be_true
    CpOrderLine.count.should eq(0)
    line.save!
    CpOrderLine.count.should eq(1)
  end

  it "reads keys given with other integer widths, as a one-column key does" do
    CpOrderLine.new(7_i64, 1, "pen").save!
    CpOrderLine.find([{7, 1}]).map(&.sku).should eq(["pen"])
    CpOrderLine.find!([{7, 1}]).size.should eq(1)
    CpOrderLine.create!(order_id: 8, line: 1_i64, sku: "pad").id.should eq({8_i64, 1})
  end

  it "writes one condition per key column, ORed as a balanced tree, on PostgreSQL" do
    query = CpOrderLine.where_primary_key([{1_i64, 1}, {1_i64, 2}, {2_i64, 1}]).query
    query.to_sql(Expression::Generator.new(CQL::Adapter::Postgres)).should eq({
      "SELECT cp_order_lines.order_id, cp_order_lines.line, cp_order_lines.sku, cp_order_lines.quantity, cp_order_lines.touched_at " \
      "FROM cp_order_lines WHERE ((cp_order_lines.order_id = $1) AND (cp_order_lines.line = $2)) OR " \
      "(((cp_order_lines.order_id = $3) AND (cp_order_lines.line = $4)) OR ((cp_order_lines.order_id = $5) AND (cp_order_lines.line = $6)))",
      [1_i64, 1, 1_i64, 2, 2_i64, 1],
    })
    expect_raises(ArgumentError, "any_of needs at least one condition") do
      CQL::ActiveRecord::IdChunks.any_of([] of Expression::ConditionBuilder)
    end
    expect_raises(ArgumentError, "does not fit") do
      CpOrderLine.create!(order_id: 1_i64, line: Int64::MAX, sku: "big")
    end
  end

  it "reads and writes more keys than one statement can bind, in chunks" do
    rows = (1..600).map { |line| {:order_id => 1_i64, :line => line, :sku => "s#{line}"} of Symbol => DB::Any }
    CpOrderLine.insert_all(rows)
    keys = (1..600).map { |line| {1_i64, line} }
    CpOrderLine.find(keys).size.should eq(600)
    CpOrderLine.where_primary_key(keys.first(450)).count.should eq(450)
    CpOrderLine.where(order_id: 1_i64).update_all(quantity: 2).should eq(600)
    CpOrderLine.delete_ids(keys.first(550)).should eq(550)
    CpOrderLine.count.should eq(50)
  end

  it "pages batches and last in key order" do
    [{2_i64, 1}, {1_i64, 2}, {1_i64, 1}, {2_i64, 2}].each { |(order_id, line)| CpOrderLine.new(order_id, line, "#{order_id}-#{line}").save! }
    batches = [] of Array(String)
    CpOrderLine.query.find_in_batches(3) { |batch| batches << batch.map(&.sku) }
    batches.should eq([["1-1", "1-2", "2-1"], ["2-2"]])
    CpOrderLine.query.last.try(&.sku).should eq("2-2")
  end

  it "puts the key back when a move rolls back, and refuses a move onto a taken key" do
    line = CpOrderLine.new(7_i64, 1, "pen").tap(&.save!)
    CpOrderLine.new(7_i64, 2, "ink").save!
    CompositeDB.transaction do
      line.line = 3
      line.save!
      raise DB::Rollback.new("undo")
    end
    line.id.should eq({7_i64, 1})
    line.sku = "PEN"
    line.save!
    CpOrderLine.find!({7_i64, 1}).sku.should eq("PEN")

    line.line = 2
    expect_raises(CQL::RecordNotUnique) { line.save! }
  end

  it "soft deletes, restores and locks by the key" do
    line = CpVersionedLine.new(7_i64, 1, "pen").tap(&.save!)
    CpVersionedLine.new(7_i64, 2, "ink").save!
    line.line = 3
    line.save!
    line.id.should eq({7_i64, 3})
    line.sku = "PEN"
    line.save! # still finds its row after the move
    CpVersionedLine.find!({7_i64, 3}).sku.should eq("PEN")

    stale = CpVersionedLine.find!({7_i64, 3})
    line.update!(sku: "newer")
    stale.sku = "stale"
    expect_raises(CQL::OptimisticLockError) { stale.save! }

    line.delete!.should be_true
    CpVersionedLine.count.should eq(1)
    line.restore!.should be_true
    CpVersionedLine.count.should eq(2)
    CpVersionedLine.delete_all.should eq(2)
    CpVersionedLine.restore_all.should eq(2)
    CpVersionedLine.count.should eq(2)
  end

  it "refuses what needs one key column with a message naming the key" do
    expect_raises(ArgumentError, "composite primary key (order_id, line): name its columns instead of id") do
      CpOrderLine.cql_column(:id)
    end
    expect_raises(ArgumentError, "a composite primary key has no one column to count") { CpOrderLine.query.cache_version }
  end

  it "keeps an id of another type working on a one-column Int64 key through a binding" do
    note = CpNote.new("hi").tap(&.save!)
    id = note.id!.to_i32.as(Int32 | String) # an association hands over such a union
    CpNote.on(CompositeDB.binding).delete!(id)
    CpNote.count.should eq(0)
    other = CpNote.new("again").tap(&.save!)
    CpNote.on(CompositeDB.binding).force_delete!(other.id!.to_s.as(Int32 | String))
    CpNote.count.should eq(0)
  end

  it "refuses an association declared on or to it" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class CpBad
        include CQL::ActiveRecord::Model({Int64, Int32})
        db_context primary_key: [:a, :b]
        property a : Int64 = 0_i64
        property b : Int32 = 0
        has_many :others, CpBad, foreign_key: :a
      end
      CRYSTAL
    success.should be_false
    error.should contain("CpBad has a composite primary key, and associations do not support composite keys yet")

    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class CpKeyed
        include CQL::ActiveRecord::Model({Int64, Int32})
        db_context primary_key: [:a, :b]
        property a : Int64 = 0_i64
        property b : Int32 = 0
      end

      class CpOwner
        include CQL::ActiveRecord::Model(Int64)
        property cp_keyed_id : Int64?
        belongs_to :cp_keyed, CpKeyed
        many_to_many :keyeds, CpKeyed, join_through: CpOwner
      end
      CRYSTAL
    success.should be_false
    error.should contain("CpKeyed has a composite primary key")

    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class CpMismatch
        include CQL::ActiveRecord::Model({Int64, Int32})
        db_context primary_key: :a
      end
      CRYSTAL
    success.should be_false
    error.should contain("is a composite key: give primary_key: [...] with one column per type")
  end

  it "passes the schema mapping check, each key column against its own property" do
    db_path = File.join(Dir.tempdir, "cql_composite_mapping_#{Random.rand(1_000_000)}.db")
    success, output, error = Snippets.run <<-CRYSTAL
      require "sqlite3"
      require "./src/cql"

      ENV["CQL_VALIDATE_SCHEMA_MAPPINGS"] = "1"

      MappedDB = CQL::Schema.define(:mapped_db, "sqlite3://#{db_path}", CQL::Adapter::SQLite) do
        table :lines do
          bigint :order_id
          integer :line
          primary_key [:order_id, :line]
        end
      end

      class MappedLine
        include CQL::ActiveRecord::Model({Int64, Int32})
        db_context MappedDB, :lines, primary_key: [:order_id, :line]
        property order_id : Int64 = 0_i64
        property line : Int32 = 0
      end

      puts "mapped"
      CRYSTAL
    error.should eq("") unless success
    success.should be_true
    output.should contain("mapped")
  ensure
    File.delete(db_path) if db_path && File.exists?(db_path)
  end
end
