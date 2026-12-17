require "./database"
require "./migrator_config"

module CQL
  # The tasks that take a database from nothing to ready: migrate, seed, set up, reset, and dump or load its
  # structure. `create`, `drop` and `exists?` are in `database.cr`.
  struct Database
    # Builds the database *url* names when it is missing, then sets it up (see `#setup`). The block builds the
    # schema, after the database exists: a schema connects when it is built.
    #
    # ```
    # CQL::Database.setup(url, CQL::Adapter::Postgres) { AppDB }
    # ```
    def self.setup(url : String, adapter : Adapter, config : MigratorConfig = MigratorConfig.new, & : -> Schema) : Database
      create(url, adapter)
      database = (yield).database
      database.setup(config)
      database
    end

    # Drops the database *url* names, then builds and sets it up again. Refused in a protected environment.
    # Build the schema in the block: connections opened before the drop keep PostgreSQL from dropping
    # (unless *force*) and are of no use after it.
    def self.reset(url : String, adapter : Adapter, config : MigratorConfig = MigratorConfig.new, force : Bool = false, & : -> Schema) : Database
      DatabaseAdmin.guard!("Resetting the database")
      drop(url, adapter, force)
      setup(url, adapter, config) { yield }
    end

    # Applies the pending migrations.
    def migrate(config : MigratorConfig = MigratorConfig.new) : Nil
      @schema.migrator(config).up
    end

    # Runs the blocks registered with `schema.seeds`, in order, in one transaction: a seed that raises leaves
    # none of them behind.
    def seed : Nil
      blocks = @schema.seed_blocks
      @schema.transaction { blocks.each(&.call) } unless blocks.empty?
    end

    # Creates the database when it is missing, applies the pending migrations, and seeds it when this call
    # applied its first migrations. True when it ran the seeds. A database without migrations is never seeded
    # here, and neither is one whose seeds failed on an earlier call (its migrations stay applied): call
    # `#seed`. Run it from one process at a time: the migration lock does not cover the seeds.
    def setup(config : MigratorConfig = MigratorConfig.new) : Bool
      create
      migrator = @schema.migrator(config)
      fresh = migrator.applied_migrations.empty?
      migrator.up
      return false if !fresh || migrator.applied_migrations.empty?
      seed
      true
    end

    # The database's structure as SQL its own client can run: every table, index and constraint, then the
    # rows of the migration ledger, so a database loaded from it has nothing pending. PostgreSQL and MySQL
    # run `pg_dump` / `mysqldump`.
    def structure_dump(config : MigratorConfig = MigratorConfig.new) : String
      "#{@schema.dialect.structure_dump(@schema)}#{LedgerRows.new(@schema, config)}"
    end

    # Writes `#structure_dump` to *path*, creating its directory.
    def structure_dump(path : String | Path, config : MigratorConfig = MigratorConfig.new) : Nil
      text = structure_dump(config)
      Dir.mkdir_p(File.dirname(path))
      File.write(path, text)
    end

    # Runs the SQL file at *path* (a `#structure_dump`) against the database, in one transaction where the
    # database's DDL is transactional. PostgreSQL and MySQL run `psql` / `mysql`. The file is trusted: it can
    # hold any statement, so this is refused in a protected environment.
    def structure_load(path : String | Path) : Nil
      DatabaseAdmin.guard!("Loading a structure file")
      raise Error.new("There is no structure file at #{path}") unless File.file?(path)
      @schema.dialect.structure_load(@schema, path.to_s)
    rescue error : File::Error
      raise Error.new("The structure file at #{path} could not be read: #{error.message}")
    end

    # :nodoc:
    # The migration ledger's rows as INSERT statements, for the end of a structure dump.
    struct LedgerRows
      # What a migration class name can hold; anything else could not be written as a literal safely.
      private NAME = /\A[A-Za-z_][\w:]*\z/

      @name : String
      @table : String

      def initialize(@schema : Schema, config : MigratorConfig)
        @name = MigrationLedger.resolve(@schema, config).migration_table_name.to_s
        @table = @schema.dialect.quote_identifier(@name)
      end

      def to_s(io : IO) : Nil
        recorded = rows
        return if recorded.empty?
        io << @schema.dialect.structure_rows_prelude
        recorded.each do |version, name|
          raise Error.new("The ledger names a migration #{name.dump}, which cannot be written to a structure file") unless name.matches?(NAME)
          io << "INSERT INTO " << @table << " (name, version) VALUES ('" << name << "', " << version << ");\n"
        end
      end

      private def rows : Array({Int64, String})
        dialect = @schema.dialect
        @schema.with_connection do |connection|
          next [] of {Int64, String} unless connection.query_one(dialect.table_exists_query, @name, as: Int64) > 0
          connection.query_all("SELECT version, name FROM #{@table} ORDER BY version", as: {Int64, String})
        end
      end
    end
  end
end
