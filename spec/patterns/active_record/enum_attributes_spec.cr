require "./spec_helper"

EnumAttrDB = CQL::Schema.define(:enum_attr_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("enum_attributes.db")) do
  table :enum_tickets do
    primary :id, Int64, auto_increment: true
    text :title
    integer :priority, default: 5
    enum_column :status, values: %w[open in_review closed], default: "open"
    integer :severity, null: true
    integer :access, default: 0
    integer :code, null: true
  end
end

@[Flags]
enum TicketAccess
  Read
  Write
end

enum TicketCode : Int64
  Small =             1
  Large = 5_000_000_000
end

enum TicketPriority
  Low    = 1
  Normal = 5
  High   = 9
end

enum TicketStatus
  Open
  InReview
  Closed
end

enum TicketSeverity
  Minor
  Major
end

class EnumTicket
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: EnumAttrDB, table: :enum_tickets

  property title : String = ""
  property priority : TicketPriority = TicketPriority::Normal
  property status : TicketStatus = TicketStatus::Open
  property severity : TicketSeverity? = nil
  property access : TicketAccess = TicketAccess::None
  property code : TicketCode? = nil

  def initialize(@title = "ticket")
  end
end

private def stored_row(id) : {Int64, String, Int64?}
  EnumAttrDB.query.from(:enum_tickets).select(:priority, :status, :severity).where(id: id).first!(as: {Int64, String, Int64?})
end

describe "enum attributes" do
  before_each { EnumAttrDB.enum_tickets.create! }
  after_each { EnumAttrDB.enum_tickets.drop! }

  it "stores an enum as its value in an integer column and as its underscored name in a text column" do
    ticket = EnumTicket.new
    ticket.priority = TicketPriority::High
    ticket.status = TicketStatus::InReview
    ticket.save!

    stored_row(ticket.id!).should eq({9_i64, "in_review", nil})
    ticket.severity = TicketSeverity::Major
    ticket.save!
    stored_row(ticket.id!).should eq({9_i64, "in_review", 1_i64})
  end

  it "reads enums back, nil included, through find, all, reload and pluck" do
    created = EnumTicket.new.tap(&.status = TicketStatus::Closed).tap(&.save!)
    found = EnumTicket.find!(created.id!)
    {found.priority, found.status, found.severity}.should eq({TicketPriority::Normal, TicketStatus::Closed, nil})
    EnumTicket.all.map(&.status).should eq([TicketStatus::Closed])
    found.reload!.status.should eq(TicketStatus::Closed)
    EnumTicket.pluck { status }.should eq([TicketStatus::Closed])
    EnumTicket.pluck { {priority, severity} }.should eq([{TicketPriority::Normal, nil}])
  end

  it "finds by enum values with keyword conditions, arrays, where.not and the typed block" do
    EnumTicket.create!(title: "a", priority: TicketPriority::Low, status: TicketStatus::Open)
    EnumTicket.create!(title: "b", priority: TicketPriority::High, status: TicketStatus::InReview)
    EnumTicket.create!(title: "c", priority: TicketPriority::High, status: TicketStatus::Closed, severity: TicketSeverity::Minor)

    EnumTicket.where(status: TicketStatus::InReview).pluck { title }.should eq(["b"])
    EnumTicket.where(priority: TicketPriority::High).order_by(title: :asc).pluck { title }.should eq(["b", "c"])
    EnumTicket.where(status: [TicketStatus::Open, TicketStatus::Closed]).order_by(title: :asc).pluck { title }.should eq(["a", "c"])
    EnumTicket.where.not(priority: TicketPriority::High).pluck { title }.should eq(["a"])
    EnumTicket.find_by!(severity: TicketSeverity::Minor).title.should eq("c")
    EnumTicket.exists?(status: TicketStatus::Closed).should be_true
    EnumTicket.where { (priority == TicketPriority::High) & (status != TicketStatus::Closed) }.pluck { title }.should eq(["b"])
    EnumTicket.where { status.in([TicketStatus::Open, TicketStatus::InReview]) }.count.should eq(2)
  end

  it "writes enums through update!, update_all, update_columns, create_with and find_or_create_by" do
    ticket = EnumTicket.create!(title: "a", status: TicketStatus::Open)
    EnumTicket.update!(ticket.id!, status: TicketStatus::Closed)
    stored_row(ticket.id!)[1].should eq("closed")

    EnumTicket.where(id: ticket.id!).update_all(priority: TicketPriority::Low)
    stored_row(ticket.id!)[0].should eq(1_i64)

    loaded = EnumTicket.find!(ticket.id!)
    loaded.update_columns(status: TicketStatus::InReview)
    stored_row(ticket.id!)[1].should eq("in_review")

    built = EnumTicket.create_with(priority: TicketPriority::High).where(status: TicketStatus::Closed).build
    {built.priority, built.status}.should eq({TicketPriority::High, TicketStatus::Closed})
    made = EnumTicket.find_or_create_by(title: "new", status: TicketStatus::InReview)
    made.status.should eq(TicketStatus::InReview)

    EnumTicket.insert_all([{title: "bulk", priority: TicketPriority::Low, status: TicketStatus::Closed}])
    EnumTicket.find_by!(title: "bulk").priority.should eq(TicketPriority::Low)
    EnumAttrDB.update.table(:enum_tickets).set(status: TicketStatus::Open).where(title: "bulk").commit
    EnumTicket.find_by!(title: "bulk").status.should eq(TicketStatus::Open)
  end

  it "tracks enum changes by value and assigns enums from stored values" do
    ticket = EnumTicket.create!(title: "a")
    ticket.changed?.should be_false
    ticket.status = TicketStatus::Closed
    ticket.changes.should eq({:status => {"open", "closed"}})
    ticket.attributes[:priority].should eq(5)

    ticket.attributes({:status => "in_review", :priority => 9} of Symbol => DB::Any)
    {ticket.status, ticket.priority}.should eq({TicketStatus::InReview, TicketPriority::High})
  end

  it "passes the schema mapping check on text and integer columns, and fails it on a float column" do
    CQL::ActiveRecord::SchemaValidator.validate_model!("EnumTicket", EnumAttrDB, :enum_tickets, {"status" => "Enum", "priority" => "Enum", "severity" => "Enum"})
    float_schema = CQL::Schema.define(:enum_float_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("enum_float.db")) do
      table :scored do
        primary :id, Int64, auto_increment: true
        double :score
      end
    end
    expect_raises(CQL::ActiveRecord::SchemaMappingError, /`scored.score` type Float64 does not match model getter `score` type Enum/) do
      CQL::ActiveRecord::SchemaValidator.validate_model!("Scored", float_schema, :scored, {"score" => "Enum"})
    end
  end

  it "raises naming the members when a stored value is not one of them" do
    EnumAttrDB.exec("INSERT INTO enum_tickets (title, priority, status) VALUES ('x', 7, 'open')")
    expect_raises(DB::MappingException, /7 is not a TicketPriority \(Low, Normal, High\)/) { EnumTicket.find_by!(title: "x") }
  end

  it "stores a flags enum's combined value as a number, and refuses a text column for one" do
    ticket = EnumTicket.new.tap(&.access = TicketAccess::Read | TicketAccess::Write).tap(&.save!)
    EnumTicket.find!(ticket.id!).access.should eq(TicketAccess::Read | TicketAccess::Write)
    EnumTicket.where(access: TicketAccess::All).count.should eq(1)
    expect_raises(ArgumentError, "TicketAccess is a @[Flags] enum: store it in an integer column, not the text column status") do
      CQL::EnumStorage.value(TicketAccess::Read, EnumAttrDB.enum_tickets.columns[:status])
    end
  end

  it "binds an Int64 enum as wide as its integer column, through update! too" do
    ticket = EnumTicket.create!(title: "a", code: TicketCode::Small)
    EnumTicket.update!(ticket.id!, code: TicketCode::Small)
    EnumTicket.find!(ticket.id!).code.should eq(TicketCode::Small)
    CQL::EnumStorage.value(TicketCode::Small, EnumAttrDB.enum_tickets.columns[:code]).should be_a(Int32)
    CQL::EnumStorage.value(TicketCode::Large, nil).should eq(5_000_000_000_i64)
  end

  it "leaves crystal-db's other reads as they were" do
    EnumAttrDB.with_connection do |connection|
      connection.query_one("SELECT 7, NULL, 'x', 'closed', 2") do |row|
        {row.read(Int32?), row.read(String?), row.read(String?), row.read(TicketStatus), row.read(TicketStatus?)}
          .should eq({7, nil, "x", TicketStatus::Closed, TicketStatus::Closed})
      end
    end
  end
end
