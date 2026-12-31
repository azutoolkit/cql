require "../spec_helper"

lib LibSQLite3
  fun spec_next_statement = sqlite3_next_stmt(SQLite3, Statement) : Statement
end

private def statements(schema : CQL::Schema) : Int32
  schema.exec_query do |connection|
    connection = connection.as(SQLite3::Connection)
    count = 0
    statement = Pointer(Void).null.as(LibSQLite3::Statement)
    while statement = LibSQLite3.spec_next_statement(connection, statement)
      break if statement.null?
      count += 1
    end
    count
  end
end

private def with_numbers(&)
  file = File.tempname("cql-statements", ".db")
  schema = CQL::Schema.define(:statement_limit, adapter: CQL::Adapter::SQLite, uri: "sqlite3://#{file}?max_pool_size=1") do
    table :numbers do
      primary :id, Int64, auto_increment: true
      integer :value
    end
  end
  schema.numbers.create!
  20.times { |value| schema.insert.into(:numbers).values(value: value).commit }
  yield schema
ensure
  schema.try(&.close)
  File.delete?(file) if file
end

describe CQL::StatementLimit do
  it "keeps a bounded number of statements, however many texts a connection has run" do
    with_numbers do |schema|
      600.times do |length|
        schema.exec_query(&.query_all("SELECT value FROM numbers WHERE id IN (#{Array.new(length + 1, "?").join(", ")})",
          args: Array.new(length + 1, &.to_i64), as: Int32)).size.should eq({length, 20}.min)
      end
      statements(schema).should be <= CQL::StatementLimit::KEPT
    end
  end

  it "keeps a bounded number after many savepoints" do
    with_numbers do |schema|
      400.times do |value|
        schema.transaction { schema.transaction { schema.insert.into(:numbers).values(value: value).commit } }
      end
      statements(schema).should be <= CQL::StatementLimit::KEPT
      schema.exec_query(&.scalar("SELECT count(*) FROM numbers")).should eq 420
    end
  end

  it "does not disturb a result set by statements prepared while it is read" do
    with_numbers do |schema|
      seen = [] of Int32
      schema.exec_query do |connection|
        connection.query("SELECT value FROM numbers ORDER BY id") do |rows|
          rows.each do
            seen << rows.read(Int32)
            30.times { |i| connection.scalar("SELECT #{seen.size * 100 + i}") }
          end
        end
      end
      seen.should eq (0...20).to_a
      statements(schema).should be <= CQL::StatementLimit::KEPT
    end
  end
end
