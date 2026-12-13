require "pg"
require "../spec_helper"
require "../../src/postgres"

# Constraint violations against a real PostgreSQL (DATABASE_URL) on both drivers: the `pg` shard's errors become
# `CQL::ConstraintError`s, and CQL's own driver keeps its classes, which carry the same names. Pending without a server.

private SUFFIX = Random::Secure.hex(4)
private OWNERS = "ce_live_owners_#{SUFFIX}"
private ITEMS  = "ce_live_items_#{SUFFIX}"

private LIVE_URL = postgres_database_url.try { |url| url.starts_with?("postgres") || url.starts_with?("cockroachdb") ? url : nil } || "postgres://localhost:1/none"

private def live_adapter : CQL::Adapter
  LIVE_URL.starts_with?("cockroachdb:") ? CQL::Adapter::CockroachDB : CQL::Adapter::Postgres
end

private def pg_shard_schema : CQL::Schema
  CQL::Schema.new(:constraint_errors_pg, LIVE_URL, live_adapter)
end

private def engine_schema : CQL::Schema
  engine = CQL::Postgres::AsyncEngine.new(CQL::Postgres::Pool.new(CQL::Postgres::Config.parse(LIVE_URL)), live_adapter)
  CQL::Schema.new(:constraint_errors_engine, LIVE_URL, live_adapter, source: CQL::Postgres::EngineSource.new(engine))
end

private def with_tables(schema : CQL::Schema, &)
  schema.exec("CREATE TABLE #{OWNERS} (id BIGINT PRIMARY KEY, email TEXT NOT NULL CONSTRAINT uq_#{OWNERS}_email UNIQUE)")
  schema.exec("CREATE TABLE #{ITEMS} (id BIGINT PRIMARY KEY, owner_id BIGINT CONSTRAINT fk_#{ITEMS}_owner REFERENCES #{OWNERS} (id), " \
              "quantity INTEGER CONSTRAINT chk_#{ITEMS}_quantity CHECK (quantity > 0))")
  schema.exec("INSERT INTO #{OWNERS} (id, email) VALUES (1, 'a@example.com')")
  yield
ensure
  schema.exec("DROP TABLE IF EXISTS #{ITEMS}")
  schema.exec("DROP TABLE IF EXISTS #{OWNERS}")
end

private def expect_names(schema : CQL::Schema) : Nil
  unique = expect_raises(CQL::RecordNotUnique) { schema.exec("INSERT INTO #{OWNERS} (id, email) VALUES (2, 'a@example.com')") }
  unique.constraint.should eq("uq_#{OWNERS}_email")
  unique.table.should eq(OWNERS)

  foreign = expect_raises(CQL::InvalidForeignKey) { schema.exec("INSERT INTO #{ITEMS} (id, owner_id, quantity) VALUES (1, 9, 1)") }
  foreign.constraint.should eq("fk_#{ITEMS}_owner")

  expect_raises(CQL::NotNullViolation) { schema.exec("INSERT INTO #{OWNERS} (id) VALUES (3)") }

  check = expect_raises(CQL::CheckViolation) { schema.exec("INSERT INTO #{ITEMS} (id, owner_id, quantity) VALUES (1, 1, 0)") }
  check.constraint.should eq("chk_#{ITEMS}_quantity")

  # A savepoint per row lets the transaction go on after a duplicate (docs: transactions.md, "Skip a Duplicate").
  schema.transaction do
    ["a@example.com", "c@example.com"].each_with_index do |email, index|
      schema.transaction { schema.exec("INSERT INTO #{OWNERS} (id, email) VALUES (#{10 + index}, '#{email}')") }
    rescue CQL::RecordNotUnique
      next
    end
  end
  schema.exec_query(&.scalar("SELECT count(*) FROM #{OWNERS} WHERE id >= 10")).should eq(1)
end

describe "constraint violations on a live PostgreSQL" do
  it "raises CQL's names from the pg shard, with its error as the cause" do
    require_postgres!
    schema = pg_shard_schema
    with_tables(schema) do
      expect_names(schema)
      error = expect_raises(CQL::ConstraintError) { schema.exec("INSERT INTO #{OWNERS} (id, email) VALUES (1, 'b@example.com')") }
      error.kind.should eq(CQL::ConstraintError::Kind::Unique)
      error.cause.should be_a(PQ::PQError)
    end
  ensure
    schema.try &.close
  end

  it "raises CQL's names from CQL's own driver, which keeps its classes" do
    require_postgres!
    schema = engine_schema
    with_tables(schema) do
      expect_names(schema)
      error = expect_raises(CQL::Postgres::UniqueViolation) { schema.exec("INSERT INTO #{OWNERS} (id, email) VALUES (1, 'b@example.com')") }
      error.sqlstate.should eq("23505")
    end
  ensure
    schema.try &.close
  end
end
