require "../spec_helper"

abstract class OutputSpecMigration < CQL::BaseMigration
  class_property timed : (Int32 | String)? = nil
end

class OutputSpecCreate < OutputSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    say "creating notes"
    create_table :output_notes do
      primary :id, Int64
      text :body
    end
    say "created", subitem: true
    suppress_messages do
      say "never shown"
      say_with_time("never shown either") { 1 }
    end
    reversible do |dir|
      dir.up do
        OutputSpecMigration.timed = say_with_time("filling notes") do
          schema.exec("INSERT INTO output_notes (body) VALUES ('a'), ('b')")
          2
        end
      end
      dir.down { say "emptying notes" }
    end
    say "done"
  end
end

class OutputSpecHandWritten < OutputSpecMigration
  def self.version : Int64
    2_i64
  end

  def up
    OutputSpecMigration.timed = say_with_time("checking") { "ok" }
  end

  def down
    announce "reverting"
    say "nothing to undo"
  end
end

# Says things in blocks that run later on a rollback, inside and outside `suppress_messages`.
class OutputSpecDeferred < OutputSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    suppress_messages do
      reversible do |dir|
        dir.up { say "quiet up" }
        dir.down { say "quiet down" }
      end
      revert { say "quiet revert" }
      revert OutputSpecHandWritten
    end
    reversible do |dir|
      dir.up { say "loud up" }
      dir.down { say "loud down" }
    end
    revert OutputSpecHandWritten
  end
end

private def with_output_migrator(*migrations : CQL::BaseMigration.class, verbose : Bool = true, &)
  original = CQL::Migrator.migrations
  db_file = File.join(Dir.tempdir, "cql_migration_output_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:migration_output, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  output = IO::Memory.new
  begin
    OutputSpecMigration.timed = nil
    CQL::Migrator.migrations = migrations.to_a.map(&.as(CQL::BaseMigration.class))
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false, output: output, verbose: verbose)), output
  ensure
    CQL::Migrator.migrations = original
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

# The lines a migration said: the migrator's tables are left out.
private def said(output : IO::Memory) : Array(String)
  output.to_s.lines.select { |line| line.starts_with?("-- ") || line.starts_with?("   -> ") }
end

describe "migration output" do
  it "writes what a migration says to the migrator's output, in order" do
    with_output_migrator(OutputSpecCreate) do |migrator, output|
      migrator.up
      lines = said(output)
      lines.size.should eq(6)
      lines[0].should eq("-- creating notes")
      lines[1].should eq("   -> created")
      lines[2].should eq("-- filling notes")
      lines[3].should match(/\A   -> \d+\.\d{4}s\z/)
      lines[4].should eq("   -> 2 rows")
      lines[5].should eq("-- done")
      OutputSpecMigration.timed.should eq(2)
    end
  end

  it "says a rollback's messages in the order the changes are undone" do
    with_output_migrator(OutputSpecCreate) do |migrator, output|
      migrator.up
      output.clear
      migrator.rollback
      said(output).should eq(["-- done", "-- emptying notes", "   -> created", "-- creating notes"])
    end
  end

  it "returns the block's value from say_with_time, and counts rows only for an integer" do
    with_output_migrator(OutputSpecCreate, OutputSpecHandWritten) do |migrator, output|
      migrator.up
      OutputSpecMigration.timed.should eq("ok")
      lines = said(output)
      lines[-2].should eq("-- checking")
      lines[-1].should match(/\A   -> \d+\.\d{4}s\z/)

      output.clear
      migrator.rollback
      said(output).should eq(["-- nothing to undo"])
      heading = output.to_s.lines.find!(&.starts_with?("== "))
      heading.should start_with("== OutputSpecHandWritten: reverting ===")
      heading.size.should eq(75)
    end
  end

  it "says nothing when the config is not verbose, and still runs the timed block" do
    with_output_migrator(OutputSpecCreate, verbose: false) do |migrator, output|
      migrator.up
      said(output).should be_empty
      OutputSpecMigration.timed.should eq(2)
    end
  end

  it "keeps a block silent when it runs later, and passes its output on to a migration it reverts" do
    with_output_migrator(OutputSpecDeferred) do |migrator, output|
      migrator.up
      said(output).should eq(["-- loud up", "-- nothing to undo"])

      output.clear
      migrator.rollback
      said(output).should eq(["-- checking", said(output)[1], "-- loud down"])
      said(output)[1].should match(/\A   -> \d+\.\d{4}s\z/)
    end
  end

  it "says nothing from a reverted migration when the config is not verbose" do
    with_output_migrator(OutputSpecDeferred, verbose: false) do |migrator, output|
      migrator.up
      migrator.rollback
      said(output).should be_empty
    end
  end

  it "says the message and no time when a timed block raises" do
    schema = CQL::Schema.new(:migration_output_raise, "sqlite3://#{File.tempname("cql_output", ".db")}", CQL::Adapter::SQLite)
    output = IO::Memory.new
    migration = OutputSpecHandWritten.new(schema)
    migration.output = output
    expect_raises(Exception, "boom") { migration.say_with_time("failing") { raise "boom" } }
    output.to_s.should eq("-- failing\n")
  ensure
    schema.try(&.close)
  end

  it "prints the migrator's tables to the same output" do
    with_output_migrator(OutputSpecCreate) do |migrator, output|
      migrator.up
      output.to_s.should contain("OutputSpecCreate")
    end
  end

  it "says to STDOUT from a migration built by hand, until its output is set" do
    schema = CQL::Schema.new(:migration_output_hand, "sqlite3://#{File.tempname("cql_output", ".db")}", CQL::Adapter::SQLite)
    output = IO::Memory.new
    migration = OutputSpecHandWritten.new(schema)
    migration.output.should be(STDOUT)
    migration.output = output
    migration.down
    output.to_s.lines.last.should eq("-- nothing to undo")
  ensure
    schema.try(&.close)
  end
end
