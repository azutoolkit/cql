require "../spec_helper"

private def with_protected_environment(&)
  previous = CQL.config.protected_environments
  CQL.config.protected_environments = [CQL.config.env]
  begin
    yield
  ensure
    CQL.config.protected_environments = previous
    ENV.delete("CQL_ALLOW_DESTRUCTIVE")
  end
end

private def task_directory(&)
  directory = File.join(Dir.tempdir, "cql_database_tasks_#{Process.pid}_#{Random::Secure.hex(4)}")
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

private def server_admin(adapter : CQL::Adapter, url : String) : CQL::DatabaseAdmin::Server
  adapter.dialect.database_admin(URI.parse(adapter.driver_uri(url))).as(CQL::DatabaseAdmin::Server)
end

describe "CQL::Database create, drop and exists" do
  describe "on SQLite" do
    it "creates the file and its directories, once, and drops it with what SQLite keeps beside it" do
      task_directory do |directory|
        file = File.join(directory, "nested", "deeper", "app.db")
        url = "sqlite3://#{file}"

        CQL::Database.exists?(url, CQL::Adapter::SQLite).should be_false
        CQL::Database.drop(url, CQL::Adapter::SQLite).should be_false
        CQL::Database.create(url, CQL::Adapter::SQLite).should be_true
        CQL::Database.create(url, CQL::Adapter::SQLite).should be_false
        CQL::Database.exists?(url, CQL::Adapter::SQLite).should be_true

        %w[-wal -shm -journal].each { |suffix| File.write(file + suffix, "x") }
        CQL::Database.drop(url, CQL::Adapter::SQLite).should be_true
        Dir.children(File.dirname(file)).should be_empty
        CQL::Database.drop(url, CQL::Adapter::SQLite).should be_false
      end
    end

    it "leaves a created file usable by a schema, and answers through schema.database" do
      task_directory do |directory|
        url = "sqlite3://#{File.join(directory, "app.db")}"
        CQL::Database.create(url, CQL::Adapter::SQLite)
        schema = CQL::Schema.new(:tasks_sqlite, url, CQL::Adapter::SQLite)
        schema.table(:things) { primary :id, Int64 }
        schema.things.create!

        schema.database.exists?.should be_true
        schema.database.create.should be_false
        schema.database.drop.should be_true
        CQL::Database.exists?(url, CQL::Adapter::SQLite).should be_false
      end
    end

    it "refuses an in-memory database, also through a schema" do
      expect_raises(ArgumentError, "an in-memory database is neither created nor dropped") do
        CQL::Database.create("sqlite3://%3Amemory%3A", CQL::Adapter::SQLite)
      end
      schema = CQL::Schema.new(:tasks_memory, "sqlite3://%3Amemory%3A?initial_pool_size=0", CQL::Adapter::SQLite)
      expect_raises(ArgumentError) { schema.database.drop }
    end

    it "finds the file the driver opens, however the URL is written" do
      task_directory do |directory|
        Dir.mkdir_p(directory)
        Dir.cd(directory) do
          {"sqlite3:./a.db" => "./a.db", "sqlite3://./db/b.db" => "./db/b.db", "sqlite3://./c%20d.db?journal_mode=wal" => "./c d.db",
           "sqlite3://#{directory}/e.db" => "#{directory}/e.db"}.each do |url, file|
            CQL::Database.create(url, CQL::Adapter::SQLite).should be_true
            File.file?(file).should be_true
            schema = CQL::Schema.new(:tasks_shapes, url, CQL::Adapter::SQLite)
            schema.exec("CREATE TABLE t (id INTEGER)")
            schema.close
            File.size(file).should be > 0
            CQL::Database.drop(url, CQL::Adapter::SQLite).should be_true
            File.exists?(file).should be_false
          end
        end
      end
    end

    it "deletes nothing that is not a SQLite database, and takes no directory for one" do
      task_directory do |directory|
        Dir.mkdir_p(directory)
        notes = File.join(directory, "notes.txt")
        File.write(notes, "not a database")
        expect_raises(CQL::Error, "is not a SQLite database") { CQL::Database.drop("sqlite3://#{notes}", CQL::Adapter::SQLite) }
        File.read(notes).should eq("not a database")
        expect_raises(ArgumentError, "names a directory") { CQL::Database.exists?("sqlite3://#{directory}", CQL::Adapter::SQLite) }
      end
    end
  end

  describe "the guard" do
    it "refuses drop in a protected environment, before anything is touched" do
      task_directory do |directory|
        file = File.join(directory, "app.db")
        url = "sqlite3://#{file}"
        CQL::Database.create(url, CQL::Adapter::SQLite)
        schema = CQL::Schema.new(:tasks_guarded, url, CQL::Adapter::SQLite)

        with_protected_environment do
          error = expect_raises(CQL::ProtectedEnvironmentError, "CQL_ALLOW_DESTRUCTIVE=1") do
            CQL::Database.drop(url, CQL::Adapter::SQLite)
          end
          {error.task, error.environment}.should eq({"Dropping the database", CQL.config.env})
          # The strategy itself refuses too: nothing reaches a drop around the guard.
          expect_raises(CQL::ProtectedEnvironmentError) { CQL::Adapter::SQLite.dialect.database_admin(URI.parse(url)).drop }
          CQL.config.protected_environments = [" #{CQL.config.env.upcase} "]
          expect_raises(CQL::ProtectedEnvironmentError) { CQL::Database.drop(url, CQL::Adapter::SQLite) }
          expect_raises(CQL::ProtectedEnvironmentError) { schema.database.drop }
          File.exists?(file).should be_true
          schema.exec("SELECT 1") # the schema was not closed either

          # create and exists? destroy nothing
          CQL::Database.create(url, CQL::Adapter::SQLite).should be_false
          CQL::Database.exists?(url, CQL::Adapter::SQLite).should be_true

          ENV["CQL_ALLOW_DESTRUCTIVE"] = "true" # only "1" lifts it
          expect_raises(CQL::ProtectedEnvironmentError) { CQL::Database.drop(url, CQL::Adapter::SQLite) }
          ENV["CQL_ALLOW_DESTRUCTIVE"] = "1"
          schema.database.drop.should be_true
        end
      end
    end

    it "protects production and nothing else unless configured" do
      CQL::Configure::Config.new.protected_environments.should eq(["production"])
    end
  end

  describe "on a server" do
    it "connects to the maintenance database of the same server, keeping the URL's options" do
      admin = server_admin(CQL::Adapter::Postgres, "postgres://app:secret@db.internal:6432/shop_production?sslmode=require")
      admin.name.should eq("shop_production")
      uri = admin.maintenance_uri
      {uri.scheme, uri.user, uri.password, uri.host, uri.port, uri.path}.should eq({"postgres", "app", "secret", "db.internal", 6432, "/postgres"})
      uri.query.should eq("sslmode=require&initial_pool_size=1&max_pool_size=1")

      # The URL's other options reach the server as written (a re-encoded %20 would arrive as a plus), and its
      # pool options give way to a pool of one.
      server_admin(CQL::Adapter::Postgres, "postgres://h/shop?application_name=my%20app&max_pool_size=40&options=-c%20search_path%3Dx")
        .maintenance_uri.query.should eq("application_name=my%20app&options=-c%20search_path%3Dx&initial_pool_size=1&max_pool_size=1")
      server_admin(CQL::Adapter::Postgres, "postgres://h/shop").maintenance_uri.query.should eq("initial_pool_size=1&max_pool_size=1")

      server_admin(CQL::Adapter::CockroachDB, "cockroachdb://root@localhost:26257/shop").maintenance_uri.to_s
        .should start_with("postgres://root@localhost:26257/defaultdb?")
      server_admin(CQL::Adapter::MySql, "mysql://root@localhost/shop").maintenance_uri.path.should eq("/")
    end

    it "quotes the database name, whatever it holds" do
      {
        CQL::Adapter::Postgres    => [%(CREATE DATABASE "my-app"), %(DROP DATABASE IF EXISTS "my-app"), %(DROP DATABASE IF EXISTS "my-app" WITH (FORCE))],
        CQL::Adapter::CockroachDB => [%(CREATE DATABASE "my-app"), %(DROP DATABASE IF EXISTS "my-app" CASCADE), %(DROP DATABASE IF EXISTS "my-app" CASCADE)],
        CQL::Adapter::MySql       => ["CREATE DATABASE `my-app`", "DROP DATABASE IF EXISTS `my-app`", "DROP DATABASE IF EXISTS `my-app`"],
      }.each do |adapter, statements|
        dialect = adapter.dialect
        [dialect.create_database_sql("my-app"), dialect.drop_database_sql("my-app"), dialect.drop_database_sql("my-app", force: true)].should eq(statements)
      end
      CQL::Adapter::Postgres.dialect.create_database_sql(%(x"; DROP DATABASE postgres; --)).should eq(%(CREATE DATABASE "x""; DROP DATABASE postgres; --"))
      CQL::Adapter::MySql.dialect.drop_database_sql("x`; DROP DATABASE mysql; --").should eq("DROP DATABASE IF EXISTS `x``; DROP DATABASE mysql; --`")
    end

    it "reads the database name as the driver does" do
      server_admin(CQL::Adapter::Postgres, "postgres://h//my%20shop").name.should eq("my shop")
      server_admin(CQL::Adapter::MySql, "mysql://h/my%20shop").name.should eq("my%20shop")
    end

    it "refuses a URL that names no database, or one with control characters" do
      expect_raises(ArgumentError, "names no database") { server_admin(CQL::Adapter::Postgres, "postgres://localhost/") }
      expect_raises(ArgumentError, "Invalid database name") { server_admin(CQL::Adapter::Postgres, "postgres://localhost/a%0Ab") }
    end

    it "creates, finds and drops a database on a live PostgreSQL, also with a session connected" do
      require_postgres!
      base = URI.parse(postgres_database_url)
      base.path = "/cql_task_spec_#{Process.pid}_#{Random::Secure.hex(3)}"
      url = base.to_s
      begin
        CQL::Database.exists?(url, CQL::Adapter::Postgres).should be_false
        CQL::Database.drop(url, CQL::Adapter::Postgres).should be_false
        CQL::Database.create(url, CQL::Adapter::Postgres).should be_true
        CQL::Database.create(url, CQL::Adapter::Postgres).should be_false
        CQL::Database.exists?(url, CQL::Adapter::Postgres).should be_true

        schema = CQL::Schema.new(:tasks_postgres, url, CQL::Adapter::Postgres)
        schema.table(:things) { primary :id, Int64 }
        schema.things.create!
        schema.database.exists?.should be_true

        # A session of another pool is connected: PostgreSQL refuses a plain drop, and force ends the session.
        other = DB.open(url)
        begin
          other.scalar("SELECT 1")
          expect_raises(Exception, "being accessed by other users") { CQL::Database.drop(url, CQL::Adapter::Postgres) }
          schema.database.drop(force: true).should be_true
        ensure
          other.close rescue nil
        end
        CQL::Database.exists?(url, CQL::Adapter::Postgres).should be_false
      ensure
        CQL::Database.drop(url, CQL::Adapter::Postgres, force: true)
      end
    end
  end
end
