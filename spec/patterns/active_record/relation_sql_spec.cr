require "./spec_helper"

RelSqlDB = CQL::Schema.define(:rel_sql_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("relation_sql.db")) do
  table :rel_sql_jobs do
    primary :id, Int64
    text :state
    integer :priority
  end

  table :rel_sql_notes do
    primary :id, Int64
    bigint :rel_sql_job_id
    text :body
  end
end

class RelSqlNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: RelSqlDB, table: :rel_sql_notes

  property rel_sql_job_id : Int64 = 0
  property body : String = ""

  def initialize(@rel_sql_job_id = 0_i64, @body = "")
  end
end

class RelSqlJob
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: RelSqlDB, table: :rel_sql_jobs

  property state : String = ""
  property priority : Int32 = 0

  has_many :notes, RelSqlNote, foreign_key: :rel_sql_job_id

  def initialize(@state = "", @priority = 0)
  end
end

private def postgres_sql(relation) : String
  relation.query.to_sql(Expression::Generator.new(CQL::Adapter::Postgres))[0]
end

describe "lock, from, with and explain on relations" do
  before_each do
    RelSqlDB.rel_sql_jobs.create!
    RelSqlDB.rel_sql_notes.create!
    [{"ready", 3}, {"ready", 1}, {"done", 2}, {"ready", 5}].each { |state, priority| RelSqlJob.new(state, priority).save! }
  end

  after_each do
    RelSqlDB.rel_sql_notes.drop!
    RelSqlDB.rel_sql_jobs.drop!
  end

  it "locks the rows it reads, and drops the lock with lock(false)" do
    relation = RelSqlJob.where(state: "ready").order_by(id: :asc).limit(2).lock(skip_locked: true)
    postgres_sql(relation).should end_with("ORDER BY rel_sql_jobs.id ASC LIMIT $2 FOR UPDATE SKIP LOCKED")
    postgres_sql(RelSqlJob.lock(:share, nowait: true)).should end_with("FOR SHARE NOWAIT")
    postgres_sql(RelSqlJob.lock(true)).should end_with("FOR UPDATE")
    postgres_sql(relation.lock(false)).should_not contain("FOR UPDATE")
    relation.query.to_sql(Expression::Generator.new(CQL::Adapter::MySql))[0].should end_with("FOR UPDATE SKIP LOCKED")
    expect_raises(ArgumentError, "Unknown lock mode") { RelSqlJob.lock(:exclusive) }
  end

  it "drops the lock from counts and aggregates, which PostgreSQL refuses beside FOR UPDATE" do
    locked = RelSqlJob.where(state: "ready").lock
    postgres_sql(locked).should end_with("FOR UPDATE")
    locked.count_query.to_sql(Expression::Generator.new(CQL::Adapter::Postgres))[0].should_not contain("FOR UPDATE")
    # SQLite refuses a lock when SQL is built, so these run only because the aggregate leaves it out
    expect_raises(CQL::DialectError) { locked.to_a }
    locked.count.should eq(3)
    locked.sum(:priority).should eq(9)
    locked.max(:priority).should eq(5)
    locked.calculate(:average, :priority).should eq(3.0)
    locked.group(:state).grouped_count.should eq({"ready" => 3})
  end

  it "reads records from a subquery under the model's table name" do
    top = RelSqlJob.order_by(priority: :desc).limit(3)
    from_top = RelSqlJob.from(top).where(state: "ready")
    from_top.to_sql.should start_with("SELECT rel_sql_jobs.id, rel_sql_jobs.state, rel_sql_jobs.priority FROM (SELECT ")
    from_top.order_by(priority: :asc).map(&.priority).should eq([3, 5])
    RelSqlJob.from(top).count.should eq(3)
    RelSqlJob.from(top).exists?.should be_true
    RelSqlJob.from(top).pluck(:priority, as: Int32).sort.should eq([2, 3, 5])
    RelSqlJob.where(state: "done").from(top).map(&.priority).should eq([2])
  end

  it "reads a joined source through the model's columns only, and refuses from after joins" do
    job = RelSqlJob.where(priority: 5).first!
    RelSqlNote.new(job.id!, "urgent").save!
    noted = RelSqlJob.joins(:notes).where("rel_sql_notes.body = ?", "urgent")
    from_noted = RelSqlJob.from(noted)
    from_noted.to_sql.should contain("FROM (SELECT rel_sql_jobs.id, rel_sql_jobs.state, rel_sql_jobs.priority FROM rel_sql_jobs INNER JOIN")
    from_noted.map(&.priority).should eq([5])
    expect_raises(ArgumentError, "call from before joins") { noted.from(RelSqlJob.query) }
  end

  it "declares a common table expression the relation can read" do
    urgent = RelSqlDB.query.from(:rel_sql_jobs).select(:id).where { rel_sql_jobs.priority >= 3 }
    relation = RelSqlJob.with(:urgent, urgent).where("rel_sql_jobs.id IN (SELECT id FROM urgent)")
    relation.to_sql.should start_with("WITH urgent AS (SELECT rel_sql_jobs.id FROM rel_sql_jobs WHERE rel_sql_jobs.priority >= ?) SELECT")
    relation.order_by(priority: :asc).map(&.priority).should eq([3, 5])
    RelSqlJob.with(:ready, RelSqlJob.where(state: "ready")).to_sql.should start_with("WITH ready AS (SELECT")
    expect_raises(ArgumentError, "already declared") { RelSqlJob.with(:urgent, urgent).with(:urgent, urgent) }
  end

  it "explains the query all runs" do
    plan = RelSqlJob.where(state: "ready").explain
    plan.should contain("rel_sql_jobs")
    RelSqlJob.explain.should_not be_empty
    RelSqlJob.joins(:notes).explain.should contain("rel_sql_notes")
  end
end
