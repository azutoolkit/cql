require "../spec_helper"

private TASKS_CONFIG = CQL::MigratorConfig.new(auto_sync: false)

# Runs tasks against a SQLite file of its own, with the two spec migrations loaded. A task gets a schema
# built for it and closed after it, as a command-line program would have.
private class TaskRunner
  getter url : String
  getter directory : String

  def initialize(@directory : String)
    @url = "sqlite3://#{File.join(@directory, "data", "app.db")}"
  end

  # How many schemas the last run built.
  getter built = 0

  def run(*args : String) : {Int32, String}
    run(args.to_a)
  end

  def run(args : Array(String)) : {Int32, String}
    io = IO::Memory.new
    built = [] of CQL::Schema
    code = CQL::Tasks.run(args, @url, CQL::Adapter::SQLite, io, TASKS_CONFIG) { schema.tap { |made| built << made } }
    @built = built.size
    built.each(&.close)
    {code, io.to_s}
  end

  def query(sql : String) : Array(String)
    schema = self.schema
    schema.exec_query(&.query_all(sql, as: String))
  ensure
    schema.try(&.close)
  end

  def schema : CQL::Schema
    schema = CQL::Schema.new(:tasks_spec, @url, CQL::Adapter::SQLite)
    schema.seeds { schema.exec("INSERT INTO tags (label) VALUES ('seeded')") }
    schema
  end
end

private def with_tasks(&)
  DatabaseTaskSpec.directory do |directory|
    DatabaseTaskSpec.with_migrations(DatabaseTaskSpec::MIGRATIONS) { yield TaskRunner.new(directory) }
  end
end

describe CQL::Tasks do
  it "creates and drops the database, saying when there was nothing to do" do
    with_tasks do |tasks|
      tasks.run("create").should eq({0, "Created the database\n"})
      tasks.run("create").should eq({0, "The database is already there\n"})
      tasks.run("drop").should eq({0, "Dropped the database\n"})
      tasks.run("drop", "--force").should eq({0, "There was no database to drop\n"})
    end
  end

  it "sets up, migrates, seeds and resets the database" do
    with_tasks do |tasks|
      tasks.run("setup").should eq({0, "The database is set up\n"})
      tasks.query("SELECT label FROM tags").should eq(%w[seeded])

      tasks.run("migrate").should eq({0, "The database is migrated\n"})
      tasks.run("seed").should eq({0, "Seeded the database\n"})
      tasks.query("SELECT label FROM tags").should eq(%w[seeded seeded])

      tasks.run("reset").should eq({0, "The database is reset\n"})
      tasks.query("SELECT label FROM tags").should eq(%w[seeded])
    end
  end

  it "rolls back, redoes and shows the status" do
    with_tasks do |tasks|
      tasks.run("setup")
      code, status = tasks.run("status")
      code.should eq(0)
      status.should contain("SetupSpecCreateNotes")
      status.scan("✔").size.should eq(2)

      tasks.run("rollback").should eq({0, "Rolled back\n"})
      tasks.query("SELECT name FROM cql_schema_migrations").should eq(%w[SetupSpecCreateNotes])
      tasks.run("migrate")
      tasks.run("rollback", "2").first.should eq(0)
      tasks.query("SELECT name FROM cql_schema_migrations").should be_empty
      tasks.run("migrate")
      tasks.run("redo").should eq({0, "Redone\n"})
      tasks.query("SELECT name FROM cql_schema_migrations ORDER BY version").should eq(%w[SetupSpecCreateNotes SetupSpecCreateTags])
    end
  end

  it "dumps the structure to a file and loads it into an empty database" do
    with_tasks do |tasks|
      path = File.join(tasks.directory, "structure.sql")
      tasks.run("setup")
      tasks.run("structure:dump", path).should eq({0, "Wrote the structure to #{path}\n"})
      File.read(path).should contain("CREATE TABLE notes")

      tasks.run("drop")
      tasks.run("create")
      tasks.run("structure:load", path).should eq({0, "Loaded the structure from #{path}\n"})
      tasks.query("SELECT name FROM cql_schema_migrations ORDER BY version").should eq(%w[SetupSpecCreateNotes SetupSpecCreateTags])
    end
  end

  it "answers an unknown task or an argument the task does not take with the task list and exit code 2, connecting to nothing" do
    with_tasks do |tasks|
      help = tasks.run("help").last
      tasks.run("purge").should eq({2, %(Unknown task "purge"\n) + help})
      tasks.run("rollback", "0").should eq({2, %(Expected a number of migrations from 1 to 2147483647, got "0"\n) + help})
      tasks.run("migrate", "--dry-run").should eq({2, %(Expected no argument, got "--dry-run"\n) + help})
      tasks.run("structure:dump", "a", "b").should eq({2, %(Expected [path], got "a b"\n) + help})

      refused = [
        %w[rollback 1 2], %w[rollback +2], %w[rollback -1], %w[rollback 1_000], %w[rollback 99999999999], ["rollback", " 2"],
        %w[drop --now], %w[drop -f], %w[drop --force --force], %w[reset force],
        %w[structure:dump -x], ["structure:dump", ""], %w[structure:load --file],
        %w[seed --help], %w[create x], %w[setup now], %w[redo 2], %w[status all], %w[pending now],
      ]
      refused.each do |args|
        tasks.run(args).first.should eq(2), "#{args} was not refused"
        tasks.built.should eq(0), "#{args} built a schema"
      end
      File.exists?(File.join(tasks.directory, "data")).should be_false # nothing was created either
    end
  end

  it "builds the schema once for a task that needs it, and not at all for one that does not" do
    with_tasks do |tasks|
      {["create"] => 0, ["setup"] => 1, ["seed"] => 1, ["migrate"] => 1, ["status"] => 1, ["pending"] => 1, ["rollback"] => 1, ["redo"] => 1,
       ["reset", "--force"] => 1, ["drop", "--force"] => 0, ["help"] => 0}.each do |args, built|
        tasks.run(args).first.should eq(0), "#{args} failed"
        tasks.built.should eq(built), "#{args} built #{tasks.built} schemas"
      end
    end
  end

  it "answers pending with exit code 1 and the pending migrations, 0 when there are none" do
    with_tasks do |tasks|
      tasks.run("create")
      code, output = tasks.run("pending")
      code.should eq(1)
      output.should eq("2 migrations are pending: SetupSpecCreateNotes (#{SetupSpecCreateNotes.version}), " \
                       "SetupSpecCreateTags (#{SetupSpecCreateTags.version}). Apply them with Migrator#up, or the migrate task.\n")

      tasks.run("migrate")
      tasks.run("pending").should eq({0, "No migration is pending\n"})
    end
  end

  it "lists the tasks for help, --help, -h and no task at all" do
    with_tasks do |tasks|
      code, output = tasks.run("help")
      code.should eq(0)
      output.lines.first.should eq("Tasks:")
      output.should contain("  rollback [n]           Roll back the newest migration, or the n newest")
      output.lines.last.should eq("  help                   List the tasks")
      CQL::Tasks.names.each { |name| output.should contain("  #{name}") }
      [["--help"], ["-h"], [] of String].each { |args| tasks.run(args).should eq({0, output}) }
    end
  end

  it "says why a task failed, cause included, and never raises, even when its io is closed" do
    with_tasks do |tasks|
      io = IO::Memory.new
      code = CQL::Tasks.run(["migrate"], tasks.url, CQL::Adapter::SQLite, io, TASKS_CONFIG) do
        raise CQL::Error.new("could not build", cause: Exception.new("the reason"))
      end
      {code, io.to_s}.should eq({1, "migrate failed: could not build: the reason\n"})

      blocked = File.join(tasks.directory, "a_file")
      File.write(blocked, "")
      tasks.run("setup")
      code, output = tasks.run("structure:dump", File.join(blocked, "structure.sql"))
      code.should eq(1)
      output.should start_with("structure:dump failed: ")

      closed = IO::Memory.new.tap(&.close)
      CQL::Tasks.run(["create"], tasks.url, CQL::Adapter::SQLite, closed, TASKS_CONFIG) { tasks.schema }.should eq(1)
      CQL::Tasks.run(["help"], tasks.url, CQL::Adapter::SQLite, closed, TASKS_CONFIG) { tasks.schema }.should eq(1)
    end
  end

  it "answers a task that fails with its message and exit code 1, never by raising" do
    with_tasks do |tasks|
      tasks.run("setup")
      DatabaseTaskSpec.with_protected_environment do
        code, output = tasks.run("reset")
        code.should eq(1)
        output.should start_with("reset failed: ")
        output.should contain("CQL_ALLOW_DESTRUCTIVE")
        tasks.run("drop").first.should eq(1)
      end
      tasks.query("SELECT label FROM tags").should eq(%w[seeded])

      missing = File.join(tasks.directory, "missing.sql")
      tasks.run("structure:load", missing).should eq({1, "structure:load failed: There is no structure file at #{missing}\n"})
    end
  end
end
