require "spec"
require "../src/cql"
require "mysql"

# Needs a MySQL or MariaDB server whose user may read the global status:
#   CQL_ENTERPRISE_URL=mysql://user:password@host:port/database crystal spec validation/mysql_statement_limit_spec.cr
MYSQL_LIMIT_URL = ENV.fetch("CQL_ENTERPRISE_URL")

private def one_connection(&)
  uri = URI.parse(MYSQL_LIMIT_URL)
  params = uri.query_params
  params["max_pool_size"] = params["initial_pool_size"] = "1"
  uri.query_params = params
  DB.open(uri) { |db| yield db }
end

private def held(db : DB::Database) : Int64
  db.query_one("SHOW GLOBAL STATUS LIKE 'Prepared_stmt_count'", as: {String, String})[1].to_i64
end

describe "statements of the mysql shard" do
  it "are closed on the server once a connection has run too many texts" do
    one_connection do |db|
      before = held(db)
      1_000.times { |i| db.scalar("SELECT #{i} + ?", 1).should eq i + 1 }
      (held(db) - before).should be <= CQL::StatementLimit::KEPT + 1
    end
  end

  it "leave nothing on the server when the connection closes" do
    one_connection do |watcher|
      before = held(watcher)
      one_connection { |db| 50.times { |i| db.scalar("SELECT #{i}").should eq i } }
      sleep 100.milliseconds
      (held(watcher) - before).should be <= 1
    end
  end
end
