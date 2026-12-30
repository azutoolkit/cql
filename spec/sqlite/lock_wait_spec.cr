require "../spec_helper"

private def with_lock_database(timeout : Int32, journal : String = "wal", & : DB::Database, String ->)
  file = File.tempname("cql_lock_wait", ".db")
  uri = "sqlite3://#{file}?busy_timeout=#{timeout}&journal_mode=#{journal}"
  DB.open(uri) do |db|
    db.exec("CREATE TABLE notes (title TEXT, at TEXT)")
    yield db, uri
  end
ensure
  {"", "-wal", "-shm", "-journal"}.each { |suffix| File.delete?("#{file}#{suffix}") }
end

# Holds the write lock for *span* in another fiber; returns once it is taken.
private def hold_write_lock(db : DB::Database, span : Time::Span) : Channel(Nil)
  held, done = Channel(Nil).new, Channel(Nil).new(1)
  spawn do
    db.transaction do |transaction|
      transaction.connection.exec("INSERT INTO notes (title) VALUES ('holder')")
      held.send(nil)
      sleep span
    end
    done.send(nil)
  end
  held.receive
  done
end

describe "waiting for SQLite's lock" do
  {"wal", "delete"}.each do |journal|
    it "lets the other fibers run, so the holder commits and the write succeeds (#{journal})" do
      with_lock_database(2000, journal) do |db|
        ticks = 0
        done = hold_write_lock(db, 100.milliseconds)
        spawn { 20.times { sleep 5.milliseconds; ticks += 1 } }

        db.exec("INSERT INTO notes (title) VALUES (?)", "waiter")
        ticks.should be > 5
        done.receive
        db.query_all("SELECT title FROM notes", as: String).should eq(["holder", "waiter"])
      end
    end
  end

  it "waits in a schema's transaction" do
    file = File.tempname("cql_lock_wait_schema", ".db")
    schema = CQL::Schema.define(:lock_wait_schema, "sqlite3://#{file}?busy_timeout=2000&journal_mode=wal", CQL::Adapter::SQLite) do
      table :notes do
        primary :id, Int64, auto_increment: true
        text :title
      end
    end
    schema.notes.create!
    done = Channel(Exception?).new(4)
    4.times do |index|
      spawn do
        schema.transaction do
          schema.exec("INSERT INTO notes (title) VALUES ('#{index}')")
          sleep 10.milliseconds
        end
        done.send(nil)
      rescue error
        done.send(error)
      end
    end

    Array.new(4) { done.receive }.compact.should be_empty
    schema.exec_query(&.scalar("SELECT COUNT(*) FROM notes")).should eq(4)
  ensure
    schema.try(&.close)
    {"", "-wal", "-shm"}.each { |suffix| File.delete?("#{file}#{suffix}") }
  end

  it "waits for a statement that writes and returns rows, and keeps its arguments" do
    with_lock_database(2000) do |db|
      done = hold_write_lock(db, 50.milliseconds)
      spawn { 10.times { GC.collect; sleep 5.milliseconds } }
      at = Time.utc(2026, 1, 2, 3, 4, 5)
      db.query_one("INSERT INTO notes (title, at) VALUES (?, ?) RETURNING title, at", "waiter", at, as: {String, Time}).should eq({"waiter", at})
      done.receive
      db.scalar("SELECT COUNT(*) FROM notes").should eq(2)
    end
  end

  it "gives up after busy_timeout, and leaves the connection usable" do
    with_lock_database(60) do |db|
      done = hold_write_lock(db, 300.milliseconds)
      waited = Time.measure do
        expect_raises(SQLite3::Exception, "database is locked") { db.exec("INSERT INTO notes (title) VALUES ('waiter')") }
      end
      waited.should be >= 60.milliseconds
      waited.should be < 280.milliseconds
      done.receive
      db.exec("INSERT INTO notes (title) VALUES ('after')").rows_affected.should eq(1)
    end
  end

  it "does not wait without a busy_timeout, nor for a transaction whose snapshot is old" do
    with_lock_database(0) do |db|
      done = hold_write_lock(db, 50.milliseconds)
      expect_raises(SQLite3::Exception, "database is locked") { db.exec("INSERT INTO notes (title) VALUES ('waiter')") }
      done.receive
    end
    with_lock_database(2000) do |db|
      db.transaction do |transaction|
        transaction.connection.scalar("SELECT COUNT(*) FROM notes")
        db.exec("INSERT INTO notes (title) VALUES ('other')")
        Time.measure do
          expect_raises(SQLite3::Exception) { transaction.connection.exec("INSERT INTO notes (title) VALUES ('stale')") }
        end.should be < 500.milliseconds
      end
    end
  end

  it "has a checkpoint wait for a reader, as it answers without failing" do
    with_lock_database(100) do |db|
      db.using_connection do |reader|
        db.using_connection do |writer|
          reader.exec("BEGIN")
          reader.scalar("SELECT COUNT(*) FROM notes")
          writer.exec("INSERT INTO notes (title) VALUES ('x')")
          waited = Time.measure { writer.query_one("PRAGMA wal_checkpoint(TRUNCATE)", as: Int32).should eq(1) }
          waited.should be >= 95.milliseconds
          Time.measure { writer.exec("/* job */\n-- night\n pragma wal_checkpoint(TRUNCATE)") }.should be >= 95.milliseconds
          reader.exec("COMMIT")
          writer.query_one("PRAGMA wal_checkpoint(TRUNCATE)", as: Int32).should eq(0)
        end
      end
    end
  end

  it "writes outside WAL while readers on other threads overlap" do
    with_lock_database(3000, "delete") do |db, uri|
      stop = Atomic(Bool).new(false)
      connections = Array.new(3) { DB.connect(uri).as(SQLite3::Connection) }
      readers = connections.map do |connection|
        Thread.new do
          until stop.get
            LibSQLite3.exec(connection, "BEGIN; SELECT COUNT(*) FROM notes", nil, nil, nil)
            Thread.sleep(40.milliseconds)
            LibSQLite3.exec(connection, "COMMIT", nil, nil, nil)
          end
        end.tap { Thread.sleep(13.milliseconds) }
      end
      begin
        waits = Array.new(5) { Time.measure { db.exec("INSERT INTO notes (title) VALUES ('x')") } }
        waits.max.should be < 1.second
      ensure
        stop.set(true)
        readers.each(&.join)
        connections.each(&.close)
      end
    end
  end

  it "lets a reader in another fiber finish outside WAL" do
    with_lock_database(2000, "delete") do |db|
      reading = Channel(Nil).new
      spawn do
        db.transaction do |transaction|
          transaction.connection.scalar("SELECT COUNT(*) FROM notes")
          reading.send(nil)
          sleep 50.milliseconds
        end
      end
      reading.receive
      Time.measure { db.exec("INSERT INTO notes (title) VALUES ('x')") }.should be < 1.second
    end
  end

  it "keeps SQLite's own wait, and its timeout, for what cannot run again" do
    with_lock_database(80, "delete") do |db|
      db.using_connection do |connection|
        db.using_connection do |other|
          connection.exec("BEGIN EXCLUSIVE")
          waited = Time.measure do
            LibSQLite3.exec(other.as(SQLite3::Connection), "INSERT INTO notes (title) VALUES ('x')", nil, nil, nil)
              .should eq(LibSQLite3::Code::BUSY.value)
          end
          waited.should be >= 75.milliseconds
          waited.should be < 1.second
          connection.exec("ROLLBACK")
        end
      end
    end
  end
end
