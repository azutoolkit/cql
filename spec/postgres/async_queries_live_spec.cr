require "pg"
require "../spec_helper"
require "../../src/postgres"

# Promises against a real PostgreSQL (DATABASE_URL) on both drivers: started together, they run on connections of
# their own at the same time. Pending without a server.

private LIVE_URL = postgres_database_url.try { |url| url.starts_with?("postgres") || url.starts_with?("cockroachdb") ? url : nil } || "postgres://localhost:1/none"

private def live_adapter : CQL::Adapter
  LIVE_URL.starts_with?("cockroachdb:") ? CQL::Adapter::CockroachDB : CQL::Adapter::Postgres
end

private def async_schemas : Array(CQL::Schema)
  engine = CQL::Postgres::AsyncEngine.new(CQL::Postgres::Pool.new(CQL::Postgres::Config.parse(LIVE_URL)), live_adapter)
  [CQL::Schema.new(:async_pg, LIVE_URL, live_adapter),
   CQL::Schema.new(:async_engine, LIVE_URL, live_adapter, source: CQL::Postgres::EngineSource.new(engine))]
end

describe "promises on a live PostgreSQL" do
  it "run at once on connections of their own, on both drivers" do
    require_postgres!
    async_schemas.each do |schema|
      Array.new(3) { CQL.async { schema.exec_query(&.scalar("SELECT 1")) } }.each(&.await) # opens the connections
      started = Time.instant
      sleeps = Array.new(3) { CQL.async { schema.exec_query(&.scalar("SELECT pg_sleep(0.3)::text")) } }
      sleeps.each(&.await)
      (Time.instant - started).should be < 0.8.seconds

      first, second = CQL.parallel(CQL.async { schema.exec_query(&.scalar("SELECT 1")) },
        CQL.async { schema.exec_query(&.scalar("SELECT 'two'")) })
      {first, second}.should eq({1, "two"})

      failing = CQL.async { schema.exec_query(&.scalar("SELECT * FROM async_no_such_table")) }
      expect_raises(Exception, /async_no_such_table|undefined table/) { failing.await }
    ensure
      schema.close
    end
  end
end
