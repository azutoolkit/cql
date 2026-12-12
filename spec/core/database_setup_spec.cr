require "../spec_helper"

class SetupSpecCreateNotes < CQL::BaseMigration
  def self.version : Int64
    100_i64
  end

  def change
    create_table :notes do
      primary :id, Int64
      text :body
      index :body, unique: true
    end
  end
end

class SetupSpecCreateTags < CQL::BaseMigration
  def self.version : Int64
    200_i64
  end

  def change
    create_table :tags do
      primary :id, Int64
      text :label
    end
  end
end

private SETUP_MIGRATIONS = [SetupSpecCreateNotes, SetupSpecCreateTags] of CQL::BaseMigration.class
private SETUP_CONFIG     = CQL::MigratorConfig.new(auto_sync: false)

private def seeded_schema(url : String, adapter : CQL::Adapter = CQL::Adapter::SQLite) : CQL::Schema
  schema = CQL::Schema.new(:setup_spec, url, adapter)
  schema.seeds { schema.exec("INSERT INTO notes (body) VALUES ('first')") }
  schema.seeds { schema.exec("INSERT INTO notes (body) VALUES ('second')") }
  schema
end

private def notes(schema : CQL::Schema) : Array(String)
  schema.exec_query(&.query_all("SELECT body FROM notes ORDER BY id", as: String))
end

private def sqlite_setup(&)
  DatabaseTaskSpec.directory do |directory|
    DatabaseTaskSpec.with_migrations(SETUP_MIGRATIONS) { yield "sqlite3://#{File.join(directory, "app.db")}", directory }
  end
end

# A schema that never connects, for the command line a client tool is run with.
private def offline_schema(adapter : CQL::Adapter, url : String) : CQL::Schema
  source = CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0"))
  CQL::Schema.new(:offline, url, adapter, source: source)
end

describe "CQL::Database setup, reset and seed" do
  it "creates the database, applies the migrations and runs the seeds in order, once" do
    sqlite_setup do |_, directory|
      url = "sqlite3://#{File.join(directory, "data", "app.db")}" # a schema could not be built here yet
      schema = nil
      database = CQL::Database.setup(url, CQL::Adapter::SQLite, SETUP_CONFIG) do
        CQL::Database.exists?(url, CQL::Adapter::SQLite).should be_true # built before the schema is
        schema = seeded_schema(url)
      end
      schema = schema.not_nil!
      begin
        database.tables.should eq(%w[cql_schema_migrations notes tags])
        notes(schema).should eq(%w[first second])

        database.setup(SETUP_CONFIG).should be_false # nothing pending, already seeded
        notes(schema).should eq(%w[first second])
      ensure
        schema.close
      end
    end
  end

  it "applies what is pending without seeding a database that already had migrations" do
    sqlite_setup do |url, _|
      schema = seeded_schema(url)
      begin
        DatabaseTaskSpec.with_migrations([SetupSpecCreateNotes] of CQL::BaseMigration.class) { schema.database.migrate(SETUP_CONFIG) }
        schema.database.setup(SETUP_CONFIG).should be_false
        schema.database.table?(:tags).should be_true
        notes(schema).should be_empty
      ensure
        schema.close
      end
    end
  end

  it "does not seed a database without migrations, nor again after seeds that failed" do
    sqlite_setup do |url, _|
      schema = CQL::Schema.new(:setup_spec, url, CQL::Adapter::SQLite)
      runs = 0
      schema.seeds { runs += 1 }
      begin
        DatabaseTaskSpec.with_migrations([] of CQL::BaseMigration.class) { schema.database.setup(SETUP_CONFIG).should be_false }
        runs.should eq(0)

        schema.seeds { raise "seed failed" }
        expect_raises(Exception, "seed failed") { schema.database.setup(SETUP_CONFIG) }
        schema.database.table?(:notes).should be_true # the migrations stay applied
        schema.database.setup(SETUP_CONFIG).should be_false
        runs.should eq(1)
      ensure
        schema.close
      end
    end
  end

  it "leaves no seed behind when one of them raises" do
    sqlite_setup do |url, _|
      schema = seeded_schema(url)
      begin
        schema.database.migrate(SETUP_CONFIG)
        schema.seeds { raise "seed failed" }
        expect_raises(Exception, "seed failed") { schema.database.seed }
        notes(schema).should be_empty
      ensure
        schema.close
      end
    end
  end

  it "drops and rebuilds the database on reset, and refuses to in a protected environment" do
    sqlite_setup do |url, _|
      first = seeded_schema(url)
      CQL::Database.setup(url, CQL::Adapter::SQLite, SETUP_CONFIG) { first }
      first.exec("INSERT INTO notes (body) VALUES ('extra')")
      first.close

      DatabaseTaskSpec.with_protected_environment do
        expect_raises(CQL::ProtectedEnvironmentError, "Resetting the database") do
          CQL::Database.reset(url, CQL::Adapter::SQLite, SETUP_CONFIG) { seeded_schema(url) }
        end
        CQL::Database.exists?(url, CQL::Adapter::SQLite).should be_true
      end

      second = seeded_schema(url) # SQLite: a schema built before the drop opens the new file on its next statement
      second.close
      rebuilt = nil
      CQL::Database.reset(url, CQL::Adapter::SQLite, SETUP_CONFIG) { rebuilt = seeded_schema(url) }
      rebuilt = rebuilt.not_nil!
      begin
        notes(rebuilt).should eq(%w[first second])
      ensure
        rebuilt.close
      end
    end
  end
end

describe "CQL::Database structure dump and load" do
  it "dumps a SQLite database as statements that rebuild it, with the applied migrations recorded" do
    sqlite_setup do |url, directory|
      source = seeded_schema(url)
      target = CQL::Schema.new(:setup_spec_copy, "sqlite3://#{File.join(directory, "copy.db")}", CQL::Adapter::SQLite)
      begin
        source.database.setup(SETUP_CONFIG)
        source.exec("CREATE VIEW long_notes AS SELECT id, body FROM notes WHERE length(body) > 10")
        source.exec(<<-SQL)
          CREATE TRIGGER tag_notes AFTER INSERT ON notes BEGIN
            INSERT INTO tags (label) VALUES ('note; ' || NEW.body);
            UPDATE tags SET label = CASE WHEN label = '' THEN 'none' ELSE label END;
          END
          SQL
        path = File.join(directory, "db", "structure.sql")
        source.database.structure_dump(path, SETUP_CONFIG)

        text = File.read(path)
        text.should eq(source.database.structure_dump(SETUP_CONFIG))
        text.should contain("CREATE TABLE notes")
        text.should contain("CREATE UNIQUE INDEX")
        text.should_not contain("sqlite_sequence")
        text.should_not contain("first") # structure and the ledger, not the rows
        text.should end_with(<<-SQL)
          INSERT INTO "cql_schema_migrations" (name, version) VALUES ('SetupSpecCreateNotes', 100);
          INSERT INTO "cql_schema_migrations" (name, version) VALUES ('SetupSpecCreateTags', 200);

          SQL

        target.database.structure_load(path)
        target.database.tables.should eq(source.database.tables)
        target.database.columns(:notes).map(&.name).should eq(source.database.columns(:notes).map(&.name))
        target.database.indexes(:notes).should eq(source.database.indexes(:notes))
        target.migrator(SETUP_CONFIG).status.map(&.state.to_s).should eq(%w[Applied Applied])
        target.database.structure_dump(SETUP_CONFIG).should eq(text)

        target.exec("INSERT INTO notes (body) VALUES ('a body long enough')") # the view and the trigger came along
        target.exec_query(&.query_all("SELECT label FROM tags", as: String)).should eq(["note; a body long enough"])
        target.exec_query(&.query_one("SELECT count(*) FROM long_notes", as: Int64)).should eq(1)
      ensure
        source.close
        target.close
      end
    end
  end

  it "loads nothing when a statement of the file fails" do
    sqlite_setup do |url, directory|
      schema = CQL::Schema.new(:setup_spec, url, CQL::Adapter::SQLite)
      begin
        path = File.join(directory, "structure.sql")
        File.write(path, "CREATE TABLE kept (id INTEGER);\nNOT A STATEMENT;\n")
        expect_raises(Exception, "syntax error") { schema.database.structure_load(path) }
        schema.database.tables.should be_empty
      ensure
        schema.close
      end
    end
  end

  it "refuses to load in a protected environment, and a file that is not there" do
    sqlite_setup do |url, directory|
      schema = CQL::Schema.new(:setup_spec, url, CQL::Adapter::SQLite)
      begin
        path = File.join(directory, "structure.sql")
        File.write(path, "CREATE TABLE loaded (id INTEGER);\n")
        DatabaseTaskSpec.with_protected_environment do
          expect_raises(CQL::ProtectedEnvironmentError, "Loading a structure file") { schema.database.structure_load(path) }
          schema.database.tables.should be_empty
          ENV["CQL_ALLOW_DESTRUCTIVE"] = "1"
          schema.database.structure_load(path)
          schema.database.tables.should eq(%w[loaded])
        end
        expect_raises(CQL::Error, "There is no structure file at") { schema.database.structure_load(File.join(directory, "missing.sql")) }
      ensure
        schema.close
      end
    end
  end

  it "refuses to write a ledger name that is not a class name" do
    sqlite_setup do |url, _|
      schema = CQL::Schema.new(:setup_spec, url, CQL::Adapter::SQLite)
      begin
        schema.database.migrate(SETUP_CONFIG)
        schema.exec("UPDATE cql_schema_migrations SET name = 'x''); DROP TABLE notes; --' WHERE version = 100")
        expect_raises(CQL::Error, "cannot be written to a structure file") { schema.database.structure_dump(SETUP_CONFIG) }
      ensure
        schema.close
      end
    end
  end

  it "splits a SQL file at the semicolons that end statements" do
    script = <<-SQL
      CREATE TABLE a (x TEXT DEFAULT 'a;b', "odd;name" TEXT, [other;name] TEXT); -- a comment; with one
      /* a block; comment */
      CREATE TRIGGER t AFTER INSERT ON a BEGIN
        UPDATE a SET x = 'it''s; END;';
        SELECT CASE WHEN 1 THEN 2 END;
      END;
      CREATE INDEX i ON a (x)
      ;; -- only a comment
      SQL
    statements = Expression::SqliteScript.statements(script)
    statements.size.should eq(3)
    statements[0].should eq(%(CREATE TABLE a (x TEXT DEFAULT 'a;b', "odd;name" TEXT, [other;name] TEXT)))
    statements[1].should start_with("-- a comment; with one\n/* a block; comment */\nCREATE TRIGGER t")
    statements[1].should end_with("END;\nEND")
    statements[2].should eq("CREATE INDEX i ON a (x)")
    Expression::SqliteScript.statements("  \n-- nothing\n").should be_empty
  end

  it "runs psql on the file, stopping at the first error, in one transaction" do
    DatabaseTaskSpec.directory do |directory|
      path = File.join(directory, "structure.sql")
      seen = File.join(directory, "seen")
      File.write(path, "SELECT 1;\n")
      schema = offline_schema(CQL::Adapter::Postgres, "postgres://user:pass@db.example:5433/mydb?sslmode=require")
      FakeExecutable.with("psql", %(printf '%s\\n' "$@" "PGPASSWORD=$PGPASSWORD" "PGSSLMODE=$PGSSLMODE" > #{seen})) do
        schema.database.structure_load(path)
      end
      File.read(seen).lines.should eq([
        "--no-psqlrc", "--no-password", "--quiet", "--set=ON_ERROR_STOP=1", "--single-transaction", "--file=#{path}",
        "--username=user", "--dbname=mydb", "--host=db.example", "--port=5433", "PGPASSWORD=pass", "PGSSLMODE=require",
      ])

      FakeExecutable.with("psql", "echo 'relation exists' >&2; exit 3") do
        expect_raises(CQL::Error, "psql failed: relation exists") { schema.database.structure_load(path) }
      end
    end
  end

  it "feeds the file to mysql, with the password in an option file that is gone afterwards" do
    DatabaseTaskSpec.directory do |directory|
      path = File.join(directory, "structure.sql")
      seen = File.join(directory, "seen")
      File.write(path, "CREATE TABLE loaded (id INT);\n")
      schema = offline_schema(CQL::Adapter::MySql, "mysql://user:pass@db.example:3307/mydb")
      FakeExecutable.with("mysql", %(printf '%s\\n' "$@" > #{seen}; cat "${1#--defaults-extra-file=}" >> #{seen}; cat >> #{seen})) do
        schema.database.structure_load(path)
      end
      lines = File.read(seen).lines
      option_file = lines.first.lchop("--defaults-extra-file=")
      lines[1..].should eq([
        "--user=user", "--host=db.example", "--port=3307", "--protocol=tcp", "mydb",
        "[client]", %(password="pass"), "CREATE TABLE loaded (id INT);",
      ])
      File.exists?(option_file).should be_false
    end
  end

  it "says CockroachDB has no structure load" do
    DatabaseTaskSpec.directory do |directory|
      path = File.join(directory, "structure.sql")
      File.write(path, "SELECT 1;\n")
      schema = offline_schema(CQL::Adapter::CockroachDB, "cockroachdb://root@localhost:26257/shop")
      expect_raises(CQL::DialectError, "cockroach sql --file") { schema.database.structure_load(path) }
    end
  end

  it "sets up a live PostgreSQL database, dumps it with pg_dump and loads the dump into another with psql" do
    require_postgres!
    pending! "pg_dump and psql are not installed" unless Process.find_executable("pg_dump") && Process.find_executable("psql")
    names = Array.new(2) { "cql_setup_spec_#{Process.pid}_#{Random::Secure.hex(3)}" }
    urls = names.map do |name|
      uri = URI.parse(postgres_database_url)
      uri.path = "/#{name}"
      uri.to_s
    end
    DatabaseTaskSpec.directory do |directory|
      DatabaseTaskSpec.with_migrations(SETUP_MIGRATIONS) do
        schemas = [] of CQL::Schema
        begin
          source = CQL::Database.setup(urls[0], CQL::Adapter::Postgres, SETUP_CONFIG) do
            seeded_schema(urls[0], CQL::Adapter::Postgres).tap { |schema| schemas << schema }
          end
          notes(schemas[0]).should eq(%w[first second])
          path = File.join(directory, "structure.sql")
          source.structure_dump(path, SETUP_CONFIG)
          File.read(path).should end_with(%(INSERT INTO "cql_schema_migrations" (name, version) VALUES ('SetupSpecCreateTags', 200);\n))

          CQL::Database.create(urls[1], CQL::Adapter::Postgres)
          schemas << CQL::Schema.new(:setup_spec_copy, urls[1], CQL::Adapter::Postgres)
          target = schemas[1].database
          target.structure_load(path)
          target.tables.should eq(source.tables)
          target.indexes(:notes).should eq(source.indexes(:notes))
          schemas[1].migrator(SETUP_CONFIG).status.map(&.state.to_s).should eq(%w[Applied Applied])
          notes(schemas[1]).should be_empty

          expect_raises(CQL::Error, "psql failed") { target.structure_load(path) } # everything is there already
        ensure
          schemas.each(&.close)
          urls.each { |url| CQL::Database.drop(url, CQL::Adapter::Postgres, force: true) }
        end
      end
    end
  end
end
