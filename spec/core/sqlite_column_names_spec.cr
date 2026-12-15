require "../spec_helper"

private def with_connection(&)
  DB.open("sqlite3::memory:") do |db|
    db.using_connection do |connection|
      connection.exec("CREATE TABLE things (id INTEGER PRIMARY KEY, label TEXT NOT NULL, size INTEGER NOT NULL)")
      50.times { |index| connection.exec("INSERT INTO things (label, size) VALUES (?, ?)", "thing #{index}", index) }
      yield connection
    end
  end
end

private def names_of(connection : DB::Connection, sql : String) : Array(Array(String))
  rows = [] of Array(String)
  connection.query(sql) do |result_set|
    result_set.each do
      rows << Array.new(result_set.column_count) { |index| result_set.column_name(index) }
      result_set.column_count.times { result_set.read }
    end
  end
  rows
end

describe "SQLite column names of a prepared statement" do
  it "gives every row, and every later run of the statement, the same String per column" do
    with_connection do |connection|
      first = names_of(connection, "SELECT id, label, size AS volume FROM things")
      first.size.should eq 50
      first.each(&.should(eq %w[id label volume]))
      first.last.each_with_index { |name, index| name.should be(first.first[index]) }

      again = names_of(connection, "SELECT id, label, size AS volume FROM things")
      again.first.each_with_index { |name, index| name.should be(first.first[index]) }
    end
  end

  it "reads the new names when the statement's columns change under it" do
    with_connection do |connection|
      names_of(connection, "SELECT * FROM things").first.should eq %w[id label size]

      connection.exec("ALTER TABLE things RENAME COLUMN label TO title")
      names_of(connection, "SELECT * FROM things").first.should eq %w[id title size]

      connection.exec("ALTER TABLE things ADD COLUMN note TEXT")
      names_of(connection, "SELECT * FROM things").first.should eq %w[id title size note]

      connection.exec("ALTER TABLE things DROP COLUMN title")
      names_of(connection, "SELECT * FROM things").first.should eq %w[id size note]
    end
  end

  it "reads names that are not ASCII" do
    with_connection do |connection|
      sql = %(SELECT id AS "naïve_列", label AS "ünï" FROM things)
      2.times { names_of(connection, sql).last.should eq ["naïve_列", "ünï"] }
    end
  end

  it "keeps two statements' names apart" do
    with_connection do |connection|
      names_of(connection, "SELECT id, label FROM things").first.should eq %w[id label]
      names_of(connection, "SELECT size, id FROM things").first.should eq %w[size id]
      names_of(connection, "SELECT id, label FROM things").first.should eq %w[id label]
    end
  end

  it "allocates no String per column once the statement has run" do
    with_connection do |connection|
      sql = "SELECT id, label, size FROM things"
      read = -> do
        connection.query(sql) do |result_set|
          result_set.each { 3.times { |index| result_set.column_name(index) } }
        end
      end
      read.call
      before = GC.stats.total_bytes
      20.times { read.call }
      # 20 runs x 50 rows x 3 columns: 3000 names. Built anew they are 16 bytes or more each.
      ((GC.stats.total_bytes - before) // 3000).should be < 4
    end
  end
end
