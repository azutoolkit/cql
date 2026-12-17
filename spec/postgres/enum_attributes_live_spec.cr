require "../spec_helper"
require "../support/native_database"

# Enum attributes against a real PostgreSQL (DATABASE_URL), on both drivers: the pg shard and CQL's native engine.
# Pending without a server.

EnumLiveDB = CQL::Schema.define(
  :enum_live,
  adapter: postgres_available? ? CQL::Adapter::Postgres : CQL::Adapter::SQLite,
  uri: postgres_available? ? postgres_database_url : spec_sqlite_uri("enum_live_fallback.db")
) do
  table :enum_live_tickets do
    primary :id, Int64, auto_increment: true
    text :title
    integer :priority, default: 5
    bigint :rank, null: true
    enum_column :status, values: %w[open in_review closed], default: "open"
  end
end

enum EnumLivePriority
  Low    = 1
  Normal = 5
  High   = 9
end

enum EnumLiveStatus
  Open
  InReview
  Closed
end

class EnumLiveTicket
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: EnumLiveDB, table: :enum_live_tickets

  property title : String = ""
  property priority : EnumLivePriority = EnumLivePriority::Normal
  property rank : EnumLivePriority? = nil
  property status : EnumLiveStatus = EnumLiveStatus::Open

  def initialize(@title = "")
  end
end

describe "enum attributes on a live PostgreSQL" do
  it "writes and reads integer, bigint and text enum columns, and queries them, on both drivers" do
    require_postgres!
    EnumLiveDB.exec("DROP TABLE IF EXISTS enum_live_tickets")
    EnumLiveDB.enum_live_tickets.create!
    begin
      ticket = EnumLiveTicket.new("a")
      ticket.priority = EnumLivePriority::High
      ticket.rank = EnumLivePriority::Low
      ticket.status = EnumLiveStatus::InReview
      ticket.save!
      EnumLiveTicket.create!(title: "b", status: EnumLiveStatus::Closed)

      EnumLiveDB.query.from(:enum_live_tickets).select(:priority, :rank, :status).where(id: ticket.id!)
        .first!(as: {Int32, Int64?, String}).should eq({9, 1_i64, "in_review"})

      found = EnumLiveTicket.find!(ticket.id!)
      {found.priority, found.rank, found.status}.should eq({EnumLivePriority::High, EnumLivePriority::Low, EnumLiveStatus::InReview})
      EnumLiveTicket.where(status: EnumLiveStatus::Closed).pluck { title }.should eq(["b"])
      EnumLiveTicket.where(rank: EnumLivePriority::Low).pluck { title }.should eq(["a"])
      EnumLiveTicket.where { priority == EnumLivePriority::Normal }.pluck { {title, rank} }.should eq([{"b", nil}])
      EnumLiveTicket.update!(ticket.id!, status: EnumLiveStatus::Open)

      open_native(postgres_database_url) do |native|
        native_found = EnumLiveTicket.on(native).find!(ticket.id!)
        {native_found.priority, native_found.rank, native_found.status}.should eq({EnumLivePriority::High, EnumLivePriority::Low, EnumLiveStatus::Open})
        EnumLiveTicket.on(native).where(status: [EnumLiveStatus::Open, EnumLiveStatus::Closed]).order_by(title: :asc).pluck { status }
          .should eq([EnumLiveStatus::Open, EnumLiveStatus::Closed])
        EnumLiveTicket.on(native).create!(title: "c", priority: EnumLivePriority::Low).priority.should eq(EnumLivePriority::Low)
      end
    ensure
      EnumLiveDB.exec("DROP TABLE IF EXISTS enum_live_tickets")
    end
  end
end
