require "../spec_helper"

# Row locks and plans on model relations against a real PostgreSQL (DATABASE_URL); pending without a server.

RelSqlLiveDB = CQL::Schema.define(
  :rel_sql_live,
  adapter: postgres_available? ? CQL::Adapter::Postgres : CQL::Adapter::SQLite,
  uri: postgres_available? ? postgres_database_url : spec_sqlite_uri("rel_sql_live_fallback.db")
) do
  table :rel_sql_live_jobs do
    primary :id, Int64, auto_increment: true
    text :state
    timestamp :updated_at, null: true
  end
end

class RelSqlLiveJob
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: RelSqlLiveDB, table: :rel_sql_live_jobs

  property state : String = ""
  property updated_at : Time?

  def initialize(@state = "")
  end
end

describe "lock and explain on a live PostgreSQL" do
  it "skips rows another transaction holds, and explains the relation" do
    require_postgres!
    RelSqlLiveDB.exec("DROP TABLE IF EXISTS rel_sql_live_jobs")
    RelSqlLiveDB.rel_sql_live_jobs.create!
    claimed = Channel(Array(Int64)).new
    release = Channel(Nil).new(1) # buffered: the ensure never waits on a fiber that already failed
    begin
      3.times { RelSqlLiveJob.new("ready").save! }
      spawn do
        RelSqlLiveDB.transaction do
          claimed.send(RelSqlLiveJob.order_by(id: :asc).limit(2).lock(skip_locked: true).map(&.id!))
          release.receive
        end
      rescue
        claimed.send([] of Int64)
      end
      first = claimed.receive
      first.size.should eq(2)
      RelSqlLiveDB.transaction do
        all_ids = RelSqlLiveDB.query.from(:rel_sql_live_jobs).select(:id).order(:id).all(as: Int64)
        RelSqlLiveJob.order_by(id: :asc).lock(skip_locked: true).map(&.id!).should eq(all_ids - first)
        # PostgreSQL refuses FOR UPDATE beside an aggregate: counts and aggregates leave the lock out, exists? keeps it
        RelSqlLiveJob.lock(skip_locked: true).count.should eq(3)
        RelSqlLiveJob.lock(skip_locked: true).limit(1).count.should eq(1)
        RelSqlLiveJob.lock(skip_locked: true).max(:id).should eq(all_ids.max)
        RelSqlLiveJob.where(id: all_ids.last).lock(skip_locked: true).exists?.should be_true
      end
      RelSqlLiveJob.where(state: "ready").explain.should contain("rel_sql_live_jobs")
      RelSqlLiveJob.cache_version.should match(/\A3-\d{20}\z/)
      RelSqlLiveJob.order_by(id: :asc).limit(2).cache_version.should match(/\A2-\d{20}\z/)
      # A window ordered by a column the version does not select: no DISTINCT in the subquery, so PostgreSQL accepts it
      RelSqlLiveJob.where(state: "ready").order_by(state: :desc).limit(2).cache_version.should match(/\A2-\d{20}\z/)
    ensure
      release.send(nil)
      Fiber.yield
      RelSqlLiveDB.rel_sql_live_jobs.drop!
    end
  end
end
