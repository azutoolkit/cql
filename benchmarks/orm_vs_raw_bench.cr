# What CQL's ActiveRecord layer costs over hand-written crystal-db: each workload runs the same statement both
# ways, against the same SQLite file, and `Benchmark.ips` prints the two side by side (time and bytes allocated
# per iteration, and how many times slower the slower one is).
#
#   crystal run --release benchmarks/orm_vs_raw_bench.cr
#   BENCH_ONLY=find crystal run --release benchmarks/orm_vs_raw_bench.cr   # one workload
#
# Nothing here is a result: numbers depend on your hardware and Crystal build.
require "benchmark"
require "sqlite3"
require "../src/cql"

BENCH_FILE = File.tempname("cql_orm_vs_raw", ".db")
BENCH_URI  = "sqlite3://#{BENCH_FILE}?max_pool_size=1&initial_pool_size=1"
at_exit { File.delete?(BENCH_FILE) }

RawSchema = CQL::Schema.define(:orm_vs_raw, adapter: CQL::Adapter::SQLite, uri: BENCH_URI) do
  table :raw_users do
    primary :id, Int64, auto_increment: true
    text :name
    text :email
    integer :age
  end

  table :raw_events do
    primary :id, Int64, auto_increment: true
    text :name
  end
end

class RawUser
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: RawSchema, table: :raw_users

  property name : String
  property email : String
  property age : Int32

  def initialize(@name, @email, @age)
  end
end

class RawEvent
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: RawSchema, table: :raw_events

  property name : String

  def initialize(@name)
  end
end

# What a hand-written data layer keeps: a plain struct and one `DB::Database`.
record PlainUser, id : Int64, name : String, email : String, age : Int32 do
  def self.read(rows : DB::ResultSet) : PlainUser
    new(rows.read(Int64), rows.read(String), rows.read(String), rows.read(Int32))
  end
end

SEEDED_USERS = 10_000
BULK_ROWS    = Array.new(500) { |index| {:name => "event #{index}"} of Symbol => DB::Any }
BULK_SQL     = "INSERT INTO raw_events (name) VALUES #{Array.new(BULK_ROWS.size, "(?)").join(", ")}"
BULK_ARGS    = BULK_ROWS.map { |row| row[:name] }

RawSchema.raw_users.create!
RawSchema.raw_events.create!
RawSchema.exec("CREATE INDEX idx_raw_users_age ON raw_users (age)")
(1..SEEDED_USERS).each_slice(500) do |ids|
  rows = ids.map { |id| {:name => "user #{id}", :email => "user#{id}@example.com", :age => 20 + id % 50} of Symbol => DB::Any }
  RawSchema.insert.into(:raw_users).values(rows).commit
end

RAW = DB.open(BENCH_URI)
at_exit { RAW.close }

BENCH_ONLY    = ENV["BENCH_ONLY"]?.try(&.downcase)
WORKLOADS_RUN = [] of String

def workload(name : String, &)
  return if BENCH_ONLY.try { |only| !name.downcase.includes?(only) }
  WORKLOADS_RUN << name
  puts name
  Benchmark.ips(warmup: 1.second, calculation: 3.seconds) { |job| yield job }
end

workload("find by id") do |job|
  job.report("cql") { RawUser.find(5_000_i64) }
  job.report("raw") do
    RAW.query_one?("SELECT id, name, email, age FROM raw_users WHERE id = ? LIMIT 1", 5_000_i64) { |rows| PlainUser.read(rows) }
  end
end

workload("where + limit 20") do |job|
  job.report("cql") { RawUser.where(age: 30).limit(20).all }
  job.report("raw") do
    RAW.query_all("SELECT id, name, email, age FROM raw_users WHERE age = ? LIMIT ?", 30, 20) { |rows| PlainUser.read(rows) }
  end
end

workload("pluck 100 names") do |job|
  job.report("cql") { RawUser.query.limit(100).pluck(:name, as: String) }
  job.report("raw") { RAW.query_all("SELECT name FROM raw_users LIMIT ?", 100, as: String) }
end

workload("insert one") do |job|
  job.report("cql") { RawEvent.new("event").create! }
  # `create!` runs in a transaction, so the hand-written side does too.
  job.report("raw") { RAW.transaction(&.connection.exec("INSERT INTO raw_events (name) VALUES (?)", "event")) }
end

workload("insert #{BULK_ROWS.size} rows in one statement") do |job|
  job.report("cql") { RawEvent.insert_all(BULK_ROWS) }
  job.report("raw") { RAW.exec(BULK_SQL, args: BULK_ARGS) }
end

abort "BENCH_ONLY=#{BENCH_ONLY} matched no workload" if WORKLOADS_RUN.empty?
