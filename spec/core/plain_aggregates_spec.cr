require "../spec_helper"
require "../../src/cql/decimal"

# The SQL of a sum or average that is read as a plain number (`CQL::Query#plain_aggregates`, which relations ask for).
# `spec/postgres/calculations_live_spec.cr` reads the values from a server.

PlainAggregatesDB = CQL::Schema.define(:plain_aggregates, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("plain_aggregates.db")) do
  table :pa_payments do
    primary :id, Int64
    bigint :cents
    float :rate
    decimal :price, precision: 10, scale: 2
  end
end

private def aggregate_sql(adapter : CQL::Adapter, & : CQL::Query -> CQL::Query) : String
  yield(PlainAggregatesDB.query.from(:pa_payments)).to_sql(Expression::Generator.new(adapter)).first
end

describe "aggregates read as plain numbers" do
  it "casts the sum and average of an integer column where the database answers a decimal" do
    {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB}.each do |adapter|
      aggregate_sql(adapter, &.sum(:cents).plain_aggregates).should eq("SELECT CAST(SUM(pa_payments.cents) AS BIGINT) FROM pa_payments")
      aggregate_sql(adapter, &.avg(:cents).plain_aggregates).should eq("SELECT CAST(AVG(pa_payments.cents) AS DOUBLE PRECISION) FROM pa_payments")
    end
    {CQL::Adapter::SQLite, CQL::Adapter::MySql}.each do |adapter|
      aggregate_sql(adapter, &.sum(:cents).plain_aggregates).should eq("SELECT SUM(pa_payments.cents) FROM pa_payments")
      aggregate_sql(adapter, &.avg(:cents).plain_aggregates).should eq("SELECT AVG(pa_payments.cents) FROM pa_payments")
    end
  end

  it "leaves the query it was cloned from as it was" do
    query = PlainAggregatesDB.query.from(:pa_payments).sum(:cents)
    query.clone.plain_aggregates.to_sql(Expression::Generator.new(CQL::Adapter::Postgres)).first.should contain("AS BIGINT")
    query.to_sql(Expression::Generator.new(CQL::Adapter::Postgres)).first.should eq("SELECT SUM(pa_payments.cents) FROM pa_payments")
  end

  it "leaves other columns, other aggregates and queries that do not ask as they are" do
    postgres = CQL::Adapter::Postgres
    aggregate_sql(postgres, &.sum(:cents)).should eq("SELECT SUM(pa_payments.cents) FROM pa_payments")
    aggregate_sql(postgres, &.sum(:rate).plain_aggregates).should eq("SELECT SUM(pa_payments.rate) FROM pa_payments")
    aggregate_sql(postgres, &.sum(:price).plain_aggregates).should eq("SELECT SUM(pa_payments.price) FROM pa_payments")
    aggregate_sql(postgres, &.max(:cents).plain_aggregates).should eq("SELECT MAX(pa_payments.cents) FROM pa_payments")
  end
end
