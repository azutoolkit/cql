require "./spec_helper"

# A composite key with a column that is itself called `id`, as in a table shared by several organisations:
# `PRIMARY KEY (org_id, id)`. The model's `property id` is then that column, and not the key of the record's row.

OrgKeyDB = CQL::Schema.define(:org_key_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("composite_key_named_id.db")) do
  table :ok_bills do
    bigint :org_id
    column :id, String
    bigint :amount
    text :note, null: true
    primary_key [:org_id, :id]
  end

  table :ok_files do
    bigint :org_id
    column :id, String
    text :name
    integer :lock_version, default: 1
    timestamp :deleted_at, null: true
    primary_key [:org_id, :id]
  end

  table :ok_notes do
    bigint :org_id
    integer :num
    bigint :id, null: true
    text :body
    primary_key [:org_id, :num]
  end
end

class OkBill
  include CQL::ActiveRecord::Model({Int64, String})
  db_context schema: OrgKeyDB, table: :ok_bills, primary_key: [:org_id, :id]

  property org_id : Int64 = 0_i64
  property id : String = ""
  property amount : Int64 = 0_i64
  property note : String?

  validate :amount, gt: -1

  def initialize(@org_id : Int64 = 0_i64, @id : String = "", @amount : Int64 = 0_i64, @note : String? = nil)
  end
end

class OkTrackedBill
  include CQL::ActiveRecord::Model({Int64, String})
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: OrgKeyDB, table: :ok_bills, primary_key: [:org_id, :id]

  class_getter destroyed = [] of {Int64, String}

  property org_id : Int64 = 0_i64
  property id : String = ""
  property amount : Int64 = 0_i64
  property note : String?

  after_destroy :remember

  def initialize(@org_id : Int64 = 0_i64, @id : String = "", @amount : Int64 = 0_i64, @note : String? = nil)
  end

  private def remember : Bool
    @@destroyed << primary_key_value
    true
  end
end

class OkFile
  include CQL::ActiveRecord::Model({Int64, String})
  include CQL::ActiveRecord::SoftDeletable
  include CQL::ActiveRecord::OptimisticLocking
  db_context schema: OrgKeyDB, table: :ok_files, primary_key: [:org_id, :id]
  optimistic_locking

  property org_id : Int64 = 0_i64
  property id : String = ""
  property name : String = ""
  property lock_version : Int32 = 1
  property deleted_at : Time?

  def initialize(@org_id : Int64 = 0_i64, @id : String = "", @name : String = "")
  end
end

# `id` is a column of the table here, but not of its key.
class OkNote
  include CQL::ActiveRecord::Model({Int64, Int32})
  db_context schema: OrgKeyDB, table: :ok_notes, primary_key: [:org_id, :num]

  property org_id : Int64 = 0_i64
  property num : Int32 = 0
  property id : Int64?
  property body : String = ""

  def initialize(@org_id : Int64 = 0_i64, @num : Int32 = 0, @id : Int64? = nil, @body : String = "")
  end
end

# The rows as `org/id/amount/note`, in key order, read without a model.
private def ok_bills : Array(String)
  OrgKeyDB.query.from(:ok_bills).order(:org_id, :id).all({org_id: Int64, id: String, amount: Int64, note: String?})
    .map { |row| "#{row[:org_id]}/#{row[:id]}/#{row[:amount]}/#{row[:note]}" }
end

describe "a composite primary key with a column named id" do
  before_each do
    OrgKeyDB.ok_bills.create!
    OrgKeyDB.ok_files.create!
    OrgKeyDB.ok_notes.create!
    OkBill.insert_all([
      {org_id: 7_i64, id: "a", amount: 5_i64, note: nil},
      {org_id: 7_i64, id: "b", amount: 6_i64, note: nil},
      {org_id: 8_i64, id: "a", amount: 1_i64, note: nil},
    ])
  end

  after_each do
    OrgKeyDB.ok_bills.drop!
    OrgKeyDB.ok_files.drop!
    OrgKeyDB.ok_notes.drop!
  end

  it "reads the column id, not the first key column, in select and pluck" do
    bills = OkBill.where(org_id: 7_i64).order(id: :asc)
    bills.select(:id).query.to_sql.should eq({"SELECT ok_bills.id FROM ok_bills WHERE ok_bills.org_id = ? ORDER BY ok_bills.id ASC", [7_i64]})
    bills.select(:id).all.map(&.id).should eq(["a", "b"])
    bills.pluck(:id, as: String).should eq(["a", "b"])
    bills.pluck(:id, :amount, as: {String, Int64}).should eq([{"a", 5_i64}, {"b", 6_i64}])
    bills.pluck { id }.should eq(["a", "b"])
    bills.pluck { {org_id, id} }.should eq([{7_i64, "a"}, {7_i64, "b"}])
    bills.pick(:id, as: String).should eq("a")
    OkBill.cql_column(:id).name.should eq(:id)
  end

  it "compares the column id, not the first key column, in where blocks" do
    OkBill.where { id == "a" }.query.to_sql.should eq({
      "SELECT ok_bills.org_id, ok_bills.id, ok_bills.amount, ok_bills.note FROM ok_bills WHERE ok_bills.id = ?", ["a"],
    })
    OkBill.where { (org_id == 7) & id.in(["a", "z"]) }.count.should eq(1)
    OkBill.where { id == "a" }.order_by(org_id: :asc).pluck { org_id }.should eq([7_i64, 8_i64])
  end

  it "updates and deletes the rows a relation selects, and no row of another first key" do
    OkBill.where(org_id: 7_i64, id: "a").update_all(note: "x").should eq(1)
    ok_bills.should eq(["7/a/5/x", "7/b/6/", "8/a/1/"])
    OkBill.where { id == "a" }.update_counters(amount: 10).should eq(2)
    ok_bills.should eq(["7/a/15/x", "7/b/6/", "8/a/11/"])
    OkBill.where(org_id: 7_i64).order(id: :desc).limit(1).update_all(note: "last").should eq(1)
    ok_bills.should eq(["7/a/15/x", "7/b/6/last", "8/a/11/"])
    OkBill.where(org_id: 7_i64, id: "a").delete_all.should eq(1)
    ok_bills.should eq(["7/b/6/last", "8/a/11/"])

    OkTrackedBill.destroyed.clear
    OkTrackedBill.where(org_id: 8_i64).delete_all.should eq(1)
    OkTrackedBill.destroyed.should eq([{8_i64, "a"}])
    ok_bills.should eq(["7/b/6/last"])
  end

  it "is new until it is saved, whatever its id holds" do
    bill = OkBill.new(9_i64, "n", 3_i64)
    bill.id.should eq("n")
    bill.new_record?.should be_true
    bill.persisted?.should be_false
    bill.save!.should be_true
    bill.id.should eq("n")
    bill.id!.should eq({9_i64, "n"})
    bill.persisted?.should be_true
    OkBill.create!(org_id: 9_i64, id: "m", amount: 2_i64).persisted?.should be_true
    ok_bills.last(2).should eq(["9/m/2/", "9/n/3/"])
  end

  it "saves, updates, reloads and deletes its own row only" do
    bill = OkBill.find!({7_i64, "a"})
    bill.note = "saved"
    bill.save!
    bill.update!(amount: 50_i64)
    bill.increment!(:amount)
    ok_bills.should eq(["7/a/51/saved", "7/b/6/", "8/a/1/"])

    OkBill.where(org_id: 7_i64, id: "a").update_all(note: "newer")
    bill.id = "typo"
    bill.reload!
    {bill.id, bill.note}.should eq({"a", "newer"})

    bill.delete!.should be_true
    bill.persisted?.should be_false
    ok_bills.should eq(["7/b/6/", "8/a/1/"])
  end

  it "moves the row when its id changes, and assigns id from attributes" do
    bill = OkBill.find!({7_i64, "a"})
    bill.attributes(id: "c")
    bill.id.should eq("c")
    bill.save!
    ok_bills.should eq(["7/b/6/", "7/c/5/", "8/a/1/"])
    bill.update!({:id => "d"} of Symbol => DB::Any)
    ok_bills.should eq(["7/b/6/", "7/d/5/", "8/a/1/"])

    OrgKeyDB.transaction do
      bill.id = "e"
      bill.save!
      raise DB::Rollback.new("undo")
    end
    bill.note = "still here"
    bill.id = "d"
    bill.save!
    ok_bills.should eq(["7/b/6/", "7/d/5/still here", "8/a/1/"])
  end

  it "reads an id outside the key as its own column, and keeps it from mass assignment" do
    note = OkNote.new(1_i64, 1, 5_i64, "first").tap(&.save!)
    OkNote.new(1_i64, 2, nil, "second").save!
    OkNote.order(num: :asc).pluck { id }.should eq([5_i64, nil])
    OkNote.where { id == 5 }.count.should eq(1)
    note.attributes({:id => 999_i64, :num => 3, :body => "edited"} of Symbol => DB::Any)
    note.save!
    OkNote.find!({1_i64, 3}).try { |row| {row.id, row.body} }.should eq({5_i64, "edited"})
  end

  it "tracks changes of the id column" do
    bill = OkTrackedBill.find!({7_i64, "a"})
    bill.changed?.should be_false
    bill.id = "c"
    bill.changes[:id].should eq({"a", "c"})
    bill.save!
    ok_bills.should eq(["7/b/6/", "7/c/5/", "8/a/1/"])
    bill.delete!.should be_true
    ok_bills.should eq(["7/b/6/", "8/a/1/"])
  end

  it "tells records of the same id in two organisations apart" do
    mine, theirs = OkBill.find!({7_i64, "a"}), OkBill.find!({8_i64, "a"})
    mine.should_not eq(theirs)
    mine.should eq(OkBill.find!({7_i64, "a"}))
    {mine => 1}.has_key?(theirs).should be_false
    OkBill.find([{8_i64, "a"}, {7_i64, "a"}]).map(&.org_id).should eq([8_i64, 7_i64])
    OkBill.query.find_in_batches(10, &.size.should(eq(3)))
    OkBill.where(id: "a").order(:org_id).includes?(theirs).should be_true
    OkBill.where(org_id: 7_i64).load.includes?(theirs).should be_false
  end

  it "is new again when its insert rolls back" do
    bill = OkBill.new(9_i64, "n", 3_i64)
    OrgKeyDB.transaction do
      bill.save!
      raise DB::Rollback.new("undo")
    end
    bill.new_record?.should be_true
    bill.id.should eq("n")
    bill.save!
    ok_bills.last.should eq("9/n/3/")
  end

  it "soft deletes, restores and locks by the key" do
    OkFile.new(8_i64, "a", "other").save!
    file = OkFile.new(7_i64, "a", "mine").tap(&.save!)
    file.update!(name: "renamed")
    stale = OkFile.find!({7_i64, "a"})
    file.update!(name: "again")
    stale.name = "stale"
    expect_raises(CQL::OptimisticLockError) { stale.save! }

    file.delete!.should be_true
    OkFile.query.pluck { {org_id, id} }.should eq([{8_i64, "a"}])
    file.restore!.should be_true
    OkFile.count.should eq(2)
    OkFile.delete_all.should eq(2)
    OkFile.restore_all.should eq(2)
    file.force_delete!.should be_true
    OkFile.query.pluck { {org_id, id} }.should eq([{8_i64, "a"}])
  end

  it "checks the id property against the column id when the mapping is validated" do
    types = {"org_id" => "Int64", "id" => "Int64", "amount" => "Int64", "note" => "String"}
    expect_raises(CQL::ActiveRecord::SchemaMappingError, "`ok_bills.id` type String does not match model getter `id` type Int64") do
      CQL::ActiveRecord::SchemaValidator.validate_model!("OkBill", OrgKeyDB, :ok_bills, types, primary_key: [:org_id, :id])
    end
    CQL::ActiveRecord::SchemaValidator.validate_model!("OkBill", OrgKeyDB, :ok_bills, types.merge({"id" => "String"}), primary_key: [:org_id, :id])
  end
end
