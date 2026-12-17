module CQL
  # Configuration for schema synchronization
  struct MigratorConfig
    property schema_file_path : String
    property schema_name : Symbol
    property schema_symbol : Symbol
    property migration_table_name : Symbol
    property? auto_sync : Bool = true
    # How long `Migrator.new` and a run wait for another migrator's migration lock (PostgreSQL, MySQL) before
    # raising; nil leaves the wait to the server's own `lock_timeout` on PostgreSQL (none by default) and waits
    # up to a year on MySQL, which counts in whole seconds. Only that wait: migrations keep theirs.
    property lock_timeout : Time::Span?
    # Whether migrators take turns through a session lock where the database has one (MySQL's `GET_LOCK`). Turn it
    # off for a server that lacks it or a pool of one connection: migrators then run unlocked, as on SQLite, so
    # run one at a time. PostgreSQL's transaction lock is not affected.
    property? session_lock : Bool = true
    # The environment variable the schema file's `uri:` line reads.
    property schema_url_env : String

    # Where the migrator prints its tables and a migration's `say` lines.
    property output : IO
    # Whether a migration's `say` and `say_with_time` lines are written. The migrator's tables are not affected.
    property? verbose : Bool = true

    property migration_namespace : String?

    def namespace_prefix : String?
      return unless value = @migration_namespace
      value = value.strip.rstrip(':')
      raise ArgumentError.new("migration_namespace must name a module") if value.empty?
      "#{value}::"
    end

    def includes_migration?(name : String) : Bool
      prefix = namespace_prefix
      prefix.nil? || name.starts_with?(prefix)
    end

    def initialize(
      @schema_file_path : String = "src/schemas/app_schema.cr",
      @schema_name : Symbol = :AppSchema,
      @schema_symbol : Symbol = :app_schema,
      @migration_table_name : Symbol = :cql_schema_migrations,
      @auto_sync : Bool? = true,
      @lock_timeout : Time::Span? = 60.seconds,
      @schema_url_env : String = "DATABASE_URL",
      @migration_namespace : String? = nil,
      @session_lock : Bool = true,
      @output : IO = STDOUT,
      @verbose : Bool = true,
    )
    end
  end
end
