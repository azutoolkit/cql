require "sqlite3"
require "./src/cql"

ENV["CQL_VALIDATE_SCHEMA_MAPPINGS"] = "1"

MappedDB = CQL::Schema.define(:mapped_db, "sqlite3:///tmp/cql_composite_mapping_195401.db", CQL::Adapter::SQLite) do
  table :lines do
    bigint :order_id
    integer :line
    primary_key [:order_id, :line]
  end
end

class MappedLine
  include CQL::ActiveRecord::Model({Int64, Int32})
  db_context MappedDB, :lines, primary_key: [:order_id, :line]
  property order_id : Int64 = 0_i64
  property line : Int32 = 0
end

puts "mapped"