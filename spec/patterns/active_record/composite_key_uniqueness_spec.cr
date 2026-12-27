require "./spec_helper"

# `validate uniqueness:` on a model whose primary key is several columns: the rows that have the value are compared
# with the key of the record's own row, not with the key its properties hold now.

UniqKeyDB = CQL::Schema.define(:uniq_key_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("composite_key_uniqueness.db")) do
  table :uk_lines do
    bigint :order_id
    integer :line
    text :sku
    text :label, null: true
    text :slot, null: true
    primary_key [:order_id, :line]
  end

  table :uk_bills do
    bigint :org_id
    column :id, String
    text :note, null: true
    primary_key [:org_id, :id]
  end

  table :uk_tokens do
    column :owner, UUID
    integer :num
    text :name
    primary_key [:owner, :num]
  end

  table :uk_readings do
    bigint :sensor_id
    timestamp :taken_at
    text :name
    primary_key [:sensor_id, :taken_at]
  end

  table :uk_tags do
    primary :id, Int64
    text :name
  end
end

class UkLine
  include CQL::ActiveRecord::Model({Int64, Int32})
  db_context schema: UniqKeyDB, table: :uk_lines, primary_key: [:order_id, :line]

  property order_id : Int64 = 0_i64
  property line : Int32 = 0
  property sku : String = ""
  property label : String?
  property slot : String?

  validate :sku, uniqueness: true
  validate :label, uniqueness: {case_sensitive: false}
  validate :slot, uniqueness: {scope: :order_id}

  def initialize(@order_id : Int64 = 0_i64, @line : Int32 = 0, @sku : String = "", @label : String? = nil, @slot : String? = nil)
  end
end

# A key column named `id`: `property id` is that column, and not the key of the record's row.
class UkBill
  include CQL::ActiveRecord::Model({Int64, String})
  db_context schema: UniqKeyDB, table: :uk_bills, primary_key: [:org_id, :id]

  property org_id : Int64 = 0_i64
  property id : String = ""
  property note : String?

  validate :note, uniqueness: true

  def initialize(@org_id : Int64 = 0_i64, @id : String = "", @note : String? = nil)
  end
end

class UkToken
  include CQL::ActiveRecord::Model({UUID, Int32})
  db_context schema: UniqKeyDB, table: :uk_tokens, primary_key: [:owner, :num]

  @[DB::Field(converter: CQL::UUIDConverter)]
  property owner : UUID = UUID.empty
  property num : Int32 = 0
  property name : String = ""

  validate :name, uniqueness: true

  def initialize(@owner : UUID = UUID.empty, @num : Int32 = 0, @name : String = "")
  end
end

class UkReading
  include CQL::ActiveRecord::Model({Int64, Time})
  db_context schema: UniqKeyDB, table: :uk_readings, primary_key: [:sensor_id, :taken_at]

  property sensor_id : Int64 = 0_i64
  property taken_at : Time = Time::UNIX_EPOCH
  property name : String = ""

  validate :name, uniqueness: true

  def initialize(@sensor_id : Int64 = 0_i64, @taken_at : Time = Time::UNIX_EPOCH, @name : String = "")
  end
end

class UkTag
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: UniqKeyDB, table: :uk_tags

  property name : String = ""

  validate :name, uniqueness: true

  def initialize(@name : String = "")
  end
end

# Two shards, chosen by a column outside the primary key
UniqKeyShardsDB = begin
  sources = %i[even odd].to_h do |shard|
    db = DB.open(spec_sqlite_uri("composite_key_uniqueness_#{shard}.db"))
    db.exec("DROP TABLE IF EXISTS uk_events")
    db.exec("CREATE TABLE uk_events (org_id INTEGER, num INTEGER, tenant_id INTEGER, name TEXT, PRIMARY KEY (org_id, num))")
    {shard, CQL::DatabaseSource.new(db).as(CQL::ConnectionSource)}
  end
  uri = spec_sqlite_uri("composite_key_uniqueness_even.db")
  schema = CQL::Schema.new(:uniq_key_shards, uri, CQL::Adapter::SQLite, source: CQL::ShardedSource.new(sources))
  schema.table :uk_events do
    bigint :org_id
    integer :num
    bigint :tenant_id
    text :name
    primary_key [:org_id, :num]
    shard_by :tenant_id, CQL::Sharding::Lookup.new(%i[even odd]) { |key| key.as(Int).even? ? :even : :odd }
  end
  schema
end

class UkEvent
  include CQL::ActiveRecord::Model({Int64, Int32})
  db_context schema: UniqKeyShardsDB, table: :uk_events, primary_key: [:org_id, :num]
  shard_by :tenant_id

  property org_id : Int64 = 0_i64
  property num : Int32 = 0
  property tenant_id : Int64 = 0_i64
  property name : String = ""

  validate :name, uniqueness: {scope: :tenant_id}

  def initialize(@org_id : Int64 = 0_i64, @num : Int32 = 0, @tenant_id : Int64 = 0_i64, @name : String = "")
  end
end

private def taken?(record, attribute : Symbol) : Bool
  !record.valid? && record.errors.added?(attribute, :taken)
end

# The SELECTs the block runs.
private def selects(&) : Array(String)
  statements = [] of String
  subscription = "composite_key_uniqueness_spec_#{Random::Secure.hex(4)}"
  CQL::Telemetry.subscribe(subscription) { |event| statements << event.sql if event.operation == :select }
  begin
    yield
  ensure
    CQL::Telemetry.unsubscribe(subscription)
  end
  statements
end

describe "validate uniqueness: on a composite primary key" do
  before_each do
    UniqKeyDB.uk_lines.create!
    UniqKeyDB.uk_bills.create!
    UniqKeyDB.uk_tokens.create!
    UniqKeyDB.uk_readings.create!
    UniqKeyDB.uk_tags.create!
  end

  after_each do
    UniqKeyDB.uk_lines.drop!
    UniqKeyDB.uk_bills.drop!
    UniqKeyDB.uk_tokens.drop!
    UniqKeyDB.uk_readings.drop!
    UniqKeyDB.uk_tags.drop!
  end

  it "refuses a value another row has to a new record, whichever part of the key they share" do
    UkLine.new(7_i64, 1, "pen").save.should be_true
    [UkLine.new(7_i64, 2, "pen"), UkLine.new(8_i64, 1, "pen"), UkLine.new(8_i64, 2, "pen")].each do |line|
      line.save.should be_false
      line.errors[:sku].should eq(["sku has already been taken"])
      line.new_record?.should be_true
    end
    UkLine.new(7_i64, 2, "ink").save.should be_true
    UkLine.count.should eq(2)
  end

  it "refuses a taken value to a new record that has the key of that row" do
    UkLine.new(7_i64, 1, "pen").save!
    taken?(UkLine.new(7_i64, 1, "pen"), :sku).should be_true
  end

  it "lets a saved record keep its own value, also while its key is being changed" do
    line = UkLine.new(7_i64, 1, "pen").tap(&.save!)
    line.save.should be_true

    line.line = 3
    line.valid?.should be_true
    line.save.should be_true
    line.save.should be_true
    UkLine.find!({7_i64, 3}).valid?.should be_true
    UkLine.count.should eq(1)
  end

  it "refuses another row's value to a saved record, also while its key is being changed to that row's" do
    UkLine.new(7_i64, 1, "pen").save!
    line = UkLine.new(7_i64, 2, "ink").tap(&.save!)
    line.sku = "pen"
    line.save.should be_false
    line.line = 1
    taken?(line, :sku).should be_true
  end

  it "checks a value two rows already have" do
    UniqKeyDB.exec("INSERT INTO uk_lines (order_id, line, sku) VALUES (7, 1, 'pen'), (7, 2, 'pen'), (7, 3, 'pen')")
    UkLine.where(sku: "pen").all.map { |line| taken?(line, :sku) }.should eq([true, true, true])
  end

  it "compares within scope:, without regard to case with case_sensitive: false, and not a nil" do
    first = UkLine.new(7_i64, 1, "a", label: "Blue", slot: "top").tap(&.save!)
    first.save.should be_true

    UkLine.new(8_i64, 1, "b", slot: "top").valid?.should be_true
    taken?(UkLine.new(7_i64, 2, "b", slot: "top"), :slot).should be_true
    taken?(UkLine.new(8_i64, 1, "b", label: "BLUE"), :label).should be_true

    first.label = "BLUE"
    first.valid?.should be_true

    UkLine.new(7_i64, 2, "b").save.should be_true
    UkLine.new(7_i64, 3, "c").save.should be_true
  end

  it "compares the row's key, and not the column, when a key column is named id" do
    UkBill.create!(UkBill.new(1_i64, "a", "rent"))
    UkBill.create!(UkBill.new(1_i64, "b", "power"))
    UkBill.create!(UkBill.new(2_i64, "a", "water"))

    taken?(UkBill.new(1_i64, "c", "rent"), :note).should be_true
    taken?(UkBill.new(1_i64, "a", "rent"), :note).should be_true # a new record, though its key is the row's
    UkBill.new(1_i64, "c", "gas").valid?.should be_true

    bill = UkBill.find!({1_i64, "a"})
    bill.valid?.should be_true
    bill.id = "z"
    bill.org_id = 9_i64
    bill.valid?.should be_true

    other = UkBill.find!({2_i64, "a"})
    other.note = "rent"
    taken?(other, :note).should be_true
    other.org_id = 1_i64
    taken?(other, :note).should be_true
  end

  it "applies through save when a key column is named id" do
    bill = UkBill.new(1_i64, "a", "rent")
    bill.save.should be_true
    bill.save.should be_true

    [UkBill.new(1_i64, "a", "rent"), UkBill.new(1_i64, "b", "rent"), UkBill.new(2_i64, "a", "rent")].each do |other|
      other.save.should be_false
      other.errors[:note].should eq(["note has already been taken"])
    end
    UkBill.new(2_i64, "a", "gas").save.should be_true

    bill.id = "z"
    bill.save.should be_true
    UkBill.find!({1_i64, "z"}).note.should eq("rent")
    UkBill.count.should eq(2)
  end

  it "reads a UUID part of the key stored as text" do
    token = UkToken.new(UUID.random, 1, "ci").tap(&.save!)
    token.save.should be_true
    taken?(UkToken.new(UUID.random, 1, "ci"), :name).should be_true
  end

  it "knows a saved record's row when the database stores its key less precisely" do
    precise = Time.utc(2026, 1, 1, nanosecond: 123_456_789) # SQLite keeps milliseconds
    reading = UkReading.new(1_i64, precise, "noon").tap(&.save!)
    reading.save.should be_true
    taken?(UkReading.new(1_i64, precise, "noon"), :name).should be_true

    other = UkReading.new(2_i64, precise, "dusk").tap(&.save!)
    other.name = "noon"
    taken?(other, :name).should be_true
  end

  it "checks a sharded record on its own shard" do
    UkEvent.new(1_i64, 1, 3_i64, "launch").save.should be_true
    event = UkEvent.new(1_i64, 2, 3_i64, "review").tap(&.save!)
    event.save.should be_true
    event.name = "launch"
    event.save.should be_false
    event.errors.added?(:name, :taken).should be_true
    UkEvent.new(1_i64, 1, 4_i64, "launch").save.should be_true
  end

  it "reads only the key columns, of at most two rows" do
    line = UkLine.new(7_i64, 1, "pen")
    selects { line.valid? }.should eq(["SELECT uk_lines.order_id, uk_lines.line FROM uk_lines WHERE uk_lines.sku = ? LIMIT ?"])
    selects { UkBill.new(1_i64, "a", "rent").valid? }.should eq(["SELECT uk_bills.org_id, uk_bills.id FROM uk_bills WHERE uk_bills.note = ? LIMIT ?"])
  end

  it "keeps the statement of a one-column key" do
    selects { UkTag.new("red").valid? }.should eq(["SELECT uk_tags.id FROM uk_tags WHERE uk_tags.name = ? LIMIT ?"])
  end
end
