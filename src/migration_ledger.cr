module CQL
  # :nodoc:
  # Which table a migrator records in. `:cql_schema_migrations` is the one default; `CQL.configure` used to
  # default to `:schema_migrations` (`:test_migrations` in test), so a database migrated under one of those
  # keeps its ledger until the application names the table or renames it. Nothing is renamed or run again.
  module MigrationLedger
    Log = CQL::ConfiguredLog

    DEFAULT = :cql_schema_migrations
    EARLIER = {:schema_migrations, :test_migrations}
    COLUMNS = %w[id name version created_at updated_at]

    @@warned = Set(Symbol).new
    @@warned_lock = Mutex.new

    # *config* as it is, unless it names the default table, that table is missing or holds no row, and a table
    # under an earlier default name has the ledger's columns (another tool's `schema_migrations` does not). An
    # empty default table is what a second migrator built with other settings leaves behind; beside an earlier
    # ledger with rows, recording in it would run every migration again.
    def self.resolve(schema : Schema, config : MigratorConfig) : MigratorConfig
      return config unless config.migration_table_name == DEFAULT
      return config unless earlier = earlier_ledger(schema)
      warn_once(earlier)
      adopted = config
      adopted.migration_table_name = earlier
      adopted
    end

    private def self.warn_once(earlier : Symbol) : Nil
      return unless @@warned_lock.synchronize { @@warned.add?(earlier) }
      Log.warn do
        "Migrations are recorded in #{earlier}, the default table name before #{DEFAULT}. Keep it by setting " \
        "`migrations_table = :#{earlier}` in CQL.configure (`migration_table_name:` on a MigratorConfig), or " \
        "rename the table to #{DEFAULT}"
      end
    end

    private def self.earlier_ledger(schema : Schema) : Symbol?
      dialect = schema.adapter.dialect
      return unless columns_query = dialect.table_columns_query
      schema.with_connection do |connection|
        exists = connection.query_one(dialect.table_exists_query, DEFAULT.to_s, as: Int64) > 0
        next if exists && rows?(connection, dialect, DEFAULT)
        EARLIER.find do |name|
          columns = connection.query_all(columns_query, name.to_s, as: String).map(&.downcase)
          COLUMNS.all? { |column| columns.includes?(column) } && (!exists || rows?(connection, dialect, name))
        end
      end
    end

    # Every server counts in 64 bits. A literal `SELECT 1` is 64-bit on MySQL and 32-bit on PostgreSQL.
    private def self.rows?(connection, dialect, table : Symbol) : Bool
      connection.query_one("SELECT COUNT(*) FROM #{dialect.quote_identifier(table.to_s)}", as: Int64) > 0
    end
  end
end
