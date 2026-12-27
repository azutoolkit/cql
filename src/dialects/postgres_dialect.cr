require "./dialect"

module Expression
  # PostgreSQL specific dialect implementation - optimized for performance
  class PostgresDialect < BaseDialect
    # A-Z only in a multibyte (UTF-8) database; a single-byte encoding also folds other letters, not handled here.
    def fold_unquoted_name(name : String) : String
      name.downcase(Unicode::CaseOptions::ASCII)
    end

    # Cache for frequently used PostgreSQL-specific strings
    @@cached_strings = {
      "postgres_drop_index_prefix"  => "DROP INDEX IF EXISTS ",
      "postgres_alter_table_prefix" => "ALTER TABLE ",
    }

    PLACEHOLDERS = Array.new(1025) { |index| "$#{index}" }

    # PostgreSQL uses $1, $2, etc. for placeholders
    def placeholder_format(param_index : Int32) : String
      (PLACEHOLDERS[param_index]? if param_index >= 0) || "$#{param_index}"
    end

    def structure_dump(uri : URI) : String
      args = ["--no-comments", "--schema-only"]
      uri.user.presence.try { |user| args << "--username=#{user}" }
      args << "--dbname=#{dump_database(uri)}"
      args.concat(server_options(uri))
      run_dump("pg_dump", args, env: dump_env(uri))
    end

    # psql stops at the first error and applies the file in one transaction, so a failed load leaves nothing.
    # It never prompts: a server that wants a password the URL does not give fails the load.
    def structure_load(schema : CQL::Schema, path : String) : Nil
      uri = URI.parse(schema.adapter.driver_uri(schema.uri))
      args = ["--no-psqlrc", "--no-password", "--quiet", "--set=ON_ERROR_STOP=1", "--single-transaction", "--file=#{path}"]
      uri.user.presence.try { |user| args << "--username=#{user}" }
      args << "--dbname=#{dump_database(uri)}"
      args.concat(server_options(uri))
      run_dump("psql", args, env: dump_env(uri))
    end

    def structure_rows_prelude : String
      "RESET search_path;\n"
    end

    private DUMP_SSL_VARIABLES = {"sslmode" => "PGSSLMODE", "sslrootcert" => "PGSSLROOTCERT", "sslcert" => "PGSSLCERT", "sslkey" => "PGSSLKEY"}

    # The password and the TLS query parameters of *uri* (`sslmode`, `sslrootcert`, `sslcert`, `sslkey`), as pg_dump
    # reads them from its environment. A parameter *uri* does not name is not passed, so pg_dump inherits it from this
    # process's environment. Other query parameters are ignored.
    private def dump_env(uri : URI) : Hash(String, String)
      env = {} of String => String
      uri.password.try { |password| env["PGPASSWORD"] = password }
      params = uri.query_params
      DUMP_SSL_VARIABLES.each { |key, variable| params[key]?.try { |value| env[variable] = value } }
      env
    end

    def auto_increment_primary_key(column : CQL::BaseColumn, col_type : String, quote : Bool = false) : String
      build_sql(64) do |str|
        str << ddl_name(column.name, quote) << " " << col_type
        if column.auto_increment?
          str << " GENERATED ALWAYS AS IDENTITY PRIMARY KEY"
        else
          str << " PRIMARY KEY"
        end
      end
    end

    # PostgreSQL-specific implementations that differ from base
    def rename_column(table_name : String, old_name : String, new_name : String, column_type : String?) : String
      "RENAME COLUMN #{old_name} TO #{new_name}"
    end

    def modify_column(table_name : String, column_name : String, column_type : String) : String
      "ALTER COLUMN #{column_name} TYPE #{column_type}"
    end

    def drop_index(index_name : String, table_name : String) : String
      "#{@@cached_strings["postgres_drop_index_prefix"]}#{index_name}"
    end

    def concurrent_index? : Bool
      true
    end

    def drop_index_concurrently(index_name : String, table_name : String) : String
      "DROP INDEX CONCURRENTLY IF EXISTS #{index_name}"
    end

    def drop_foreign_key(table_name : String, constraint_name : String) : String
      "DROP CONSTRAINT #{constraint_name}"
    end

    def rename_table(old_name : String, new_name : String) : String
      "#{@@cached_strings["postgres_alter_table_prefix"]}#{old_name} RENAME TO #{new_name}"
    end

    # Table operations using cached strings
    def truncate_table(table_name : String) : String
      "TRUNCATE TABLE #{table_name}"
    end

    # Column operations - using optimized helper methods
    def define_column(
      column_name : String,
      column_type : String,
      default_value : DB::Any?,
      nullable : Bool,
      unique : Bool,
      timestamp_column : Bool,
    ) : String
      # For timestamp columns, use the database function directly (without quoting)
      if timestamp_column && default_value.is_a?(String) && default_value == "CURRENT_TIMESTAMP"
        build_sql(128) do |str|
          str << column_name << " " << column_type
          str << " DEFAULT " << default_value
          str << " NOT NULL" unless nullable
          str << " UNIQUE" if unique
        end
      else
        build_column_definition(column_name, column_type, default_value, nullable, unique)
      end
    end

    def drop_column(column_name : String) : String
      "DROP COLUMN #{column_name}"
    end

    # Index operations - using optimized helper
    def create_index(
      index_name : String,
      table_name : String,
      columns : Array(String),
      unique : Bool,
    ) : String
      build_create_index(index_name, table_name, columns, unique)
    end

    # Foreign key operations
    def add_foreign_key(
      constraint_name : String,
      table_name : String,
      columns : Array(String),
      references_table : String,
      references_columns : Array(String),
      on_delete : String,
      on_update : String,
    ) : String
      build_sql(256) do |str|
        str << "ADD CONSTRAINT " << constraint_name
        str << " FOREIGN KEY (" << columns.join(", ") << ")"
        str << " REFERENCES " << references_table
        str << " (" << references_columns.join(", ") << ")"
        str << " ON DELETE " << on_delete
        str << " ON UPDATE " << on_update
      end
    end

    def define_foreign_key(fk : CQL::ForeignKey, quote : Bool = false) : String
      build_sql(256) do |str|
        fk.name.try { |name| str << "CONSTRAINT " << ddl_name(name, quote) << " " }
        str << "FOREIGN KEY (" << ddl_names(fk.columns, quote) << ")"
        str << " REFERENCES " << ddl_name(fk.references_table, quote)
        str << " (" << ddl_names(fk.references_columns, quote) << ")"
        str << " ON DELETE " << referential_action(fk.on_delete) unless fk.on_delete == :no_action
        str << " ON UPDATE " << referential_action(fk.on_update) unless fk.on_update == :no_action
      end
    end

    def define_exclusion_constraint(constraint : CQL::ExclusionConstraint, quote : Bool = false) : String
      "CONSTRAINT #{ddl_name(constraint.name, quote)} EXCLUDE #{constraint.definition}"
    end

    def display_name : String
      "PostgreSQL"
    end

    def format_ilike(column : String, placeholder : String) : String
      "#{column} ILIKE #{placeholder}"
    end

    # PostgreSQL takes the path as a text[] literal: `{a,b,0}`.
    def json_path_param(path : Expression::JsonPath) : String
      "{#{path.segments.join(",")}}"
    end

    def format_json_text(column : String, path_placeholder : String) : String
      "#{column} #>> #{path_placeholder}::text[]"
    end

    def format_json_contains(column : String, placeholder : String) : String
      "#{column} @> #{placeholder}::jsonb"
    end

    def format_geo_within(column : String, longitude : String, latitude : String, meters : String) : String
      point = "ST_SetSRID(ST_MakePoint(#{longitude}::float8, #{latitude}::float8), 4326)::geography"
      "ST_DWithin(#{column}::geography, #{point}, #{meters}::float8)"
    end

    def format_not_ilike(column : String, placeholder : String) : String
      "#{column} NOT ILIKE #{placeholder}"
    end

    # The SUM of a bigint is numeric. A sum past 64 bits is an error of the database, not a wrapped number.
    def integer_sum(sum : String) : String
      "CAST(#{sum} AS BIGINT)"
    end

    # The AVG of any integer is numeric.
    def float_average(average : String) : String
      "CAST(#{average} AS DOUBLE PRECISION)"
    end

    def format_distinct_on(columns : Array(String)) : String
      "DISTINCT ON (#{columns.join(", ")}) "
    end

    # PostgreSQL returns one text column per plan line.
    def format_plan_row(columns : Array(String)) : String
      columns.first
    end

    def supports_returning? : Bool
      true
    end

    def supports_transactional_ddl? : Bool
      true
    end

    # `pg_advisory_xact_lock` on the bound key: held until the transaction ends.
    def migration_lock_sql : String?
      "SELECT pg_advisory_xact_lock(#{placeholder_format(1)})"
    end

    # `SHOW transaction_isolation` reads the level in lower case ("read committed") and takes no snapshot.
    def transaction_isolation_sql : String?
      "SHOW transaction_isolation"
    end

    def transaction_modes_sql(isolation : CQL::IsolationLevel?, read_only : Bool) : String?
      set_transaction_sql(isolation, read_only)
    end

    # SQLSTATE 40001 and 40P01 from CQL's own driver only (the `pg` shard's errors are not retried).
    def retryable_transaction_error?(error : Exception) : Bool
      error.is_a?(CQL::Postgres::SerializationFailure | CQL::Postgres::DeadlockDetected)
    end

    # A server's ERROR answer (CQL's driver, or the `pg` shard when loaded) or a request never sent (CQL's driver may
    # wrap that in crystal-db's `ConnectionLost`, which alone can follow a sent one); not a FATAL or 08 answer (a pooler
    # that lost the server) nor 40003 (CockroachDB's ambiguous COMMIT), which may follow a commit.
    def commit_refused?(error : Exception) : Bool
      {% if @top_level.has_constant?(:PQ) %}
        if error.is_a?(PQ::PQError)
          severity = error.field_message(:severity_unlocalized) || error.field_message(:severity)
          return definite_refusal?(severity.to_s, error.field_message(:code).to_s)
        end
      {% end %}
      return definite_refusal?(error.severity, error.sqlstate) if error.is_a?(CQL::Postgres::ServerError)
      return error.cause.is_a?(CQL::Postgres::ConnectionClosed) if error.is_a?(::DB::ConnectionLost)
      error.is_a?(CQL::Postgres::TransactionAborted | CQL::Postgres::ConnectionClosed)
    end

    # The `pg` shard's error, by SQLSTATE. CQL's own driver raises classes that already carry the names.
    def constraint_error(error : Exception) : CQL::ConstraintError?
      {% if @top_level.has_constant?(:PQ) %}
        if error.is_a?(PQ::PQError) && (kind = CQL::ConstraintError::SQLSTATE_KINDS[error.field_message(:code).to_s]?)
          column = error.field_message(:column_name)
          return CQL::ConstraintError.build(kind, error, constraint: error.field_message(:constraint_name),
            table: error.field_message(:table_name), columns: column ? [column] : [] of String)
        end
      {% end %}
      nil
    end

    private def definite_refusal?(severity : String, sqlstate : String) : Bool
      severity == "ERROR" && !sqlstate.starts_with?("08") && sqlstate != "40003"
    end

    # REPEATABLE READ and SERIALIZABLE take their snapshot at the lock statement, before it waits.
    def migration_lock_isolation_safe?(level : String) : Bool
      level.in?("read committed", "read uncommitted")
    end

    # The server's `lock_timeout` as text, such as "0" or "1min".
    def lock_timeout_sql : String?
      "SELECT current_setting('lock_timeout')"
    end

    # `true`: SET LOCAL, so the bound ends with the transaction.
    def set_lock_timeout_sql : String?
      "SELECT set_config('lock_timeout', #{placeholder_format(1)}, true)"
    end

    # SQLSTATE 55P03 (lock_not_available), from CQL's own driver or, when the app loads it, the `pg` shard.
    def lock_timed_out?(error : Exception) : Bool
      {% if @top_level.has_constant?(:PQ) %}
        return error.field_message(:code) == "55P03" if error.is_a?(PQ::PQError)
      {% end %}
      error.is_a?(CQL::Postgres::ServerError) && error.sqlstate == "55P03"
    end

    def format_returning(columns : Array(String)) : String
      return "" if columns.empty?
      " RETURNING #{columns.join(", ")}"
    end

    # PostgreSQL supports RETURNING for both UPDATE and DELETE
    def format_update_returning(columns : Array(String)) : String
      format_returning(columns)
    end

    def format_delete_returning(columns : Array(String)) : String
      format_returning(columns)
    end

    def zoned_timestamp_type(column_type : String, precision : Int32?) : String
      timestamp_type("TIMESTAMPTZ", precision)
    end

    def array_type(element_type : String) : String
      "#{element_type}[]"
    end

    # A value holding a backslash becomes an `E'...'` literal with backslashes doubled, which reads the same
    # whether `standard_conforming_strings` is on or off; a plain literal would treat `\` as an escape when off.
    protected def quote_string_literal(value : String) : String
      return super unless value.includes?('\\')

      "E'#{value.gsub({'\\' => "\\\\", '\'' => "''"})}'"
    end

    # Returns the SQL function for the current timestamp (evaluated by database)
    def current_timestamp : String
      "CURRENT_TIMESTAMP"
    end

    def table_exists_query : String
      "SELECT count(to_regclass($1))"
    end

    def table_columns_query : String?
      "SELECT attname::text FROM pg_attribute WHERE attrelid = to_regclass($1) AND attnum > 0 AND NOT attisdropped"
    end

    # CQL's PostgreSQL driver percent-decodes the path.
    def database_name(uri : URI) : String
      URI.decode(uri.path.lstrip('/'))
    end

    def maintenance_database : String
      "postgres"
    end

    def database_exists_query : String
      "SELECT count(*) FROM pg_database WHERE datname = $1"
    end

    # `WITH (FORCE)` is PostgreSQL 13 and later.
    def drop_database_sql(name : String, force : Bool = false) : String
      "DROP DATABASE IF EXISTS #{quote_identifier(name)}#{" WITH (FORCE)" if force}"
    end

    def create_enum(name : String, values : Array(String)) : String
      "CREATE TYPE #{name} AS ENUM (#{values.join(", ") { |value| quote_string_literal(value) }})"
    end

    def drop_enum(name : String) : String
      "DROP TYPE #{name}"
    end

    # A value added inside a transaction cannot be used before that transaction commits.
    def add_enum_value(name : String, value : String, before : String? = nil, after : String? = nil) : String
      place = before ? " BEFORE #{quote_string_literal(before)}" : (after ? " AFTER #{quote_string_literal(after)}" : "")
      "ALTER TYPE #{name} ADD VALUE #{quote_string_literal(value)}#{place}"
    end

    def rename_enum_value(name : String, from : String, to : String) : String
      "ALTER TYPE #{name} RENAME VALUE #{quote_string_literal(from)} TO #{quote_string_literal(to)}"
    end

    def enum_type_name(name : String) : String
      name
    end

    # PostgreSQL keeps every generated column in the row (up to version 17).
    def generated_column(expression : String, stored : Bool) : String
      return super if stored
      raise CQL::DialectError.new(display_name, "virtual generated columns", "Leave out stored: false: the column is kept in the row.")
    end

    def enable_extension(name : String) : String
      "CREATE EXTENSION IF NOT EXISTS #{quote_identifier(name)}"
    end

    def disable_extension(name : String) : String
      "DROP EXTENSION IF EXISTS #{quote_identifier(name)}"
    end

    def create_namespace(name : String) : String
      "CREATE SCHEMA #{name}"
    end

    def drop_namespace(name : String) : String
      "DROP SCHEMA #{name}"
    end

    # The clause starts a line of its own: a query may end in a `--` comment.
    def create_materialized_view(name : String, query : String, with_data : Bool = true) : String
      "CREATE MATERIALIZED VIEW #{name} AS #{query}#{"\nWITH NO DATA" unless with_data}"
    end

    # *concurrently* keeps the view readable while it refreshes; PostgreSQL asks for a unique index on it.
    def refresh_materialized_view(name : String, concurrently : Bool = false) : String
      "REFRESH MATERIALIZED VIEW #{"CONCURRENTLY " if concurrently}#{name}"
    end

    def drop_materialized_view(name : String) : String
      "DROP MATERIALIZED VIEW #{name}"
    end

    def schema_inspector(reader : CQL::SchemaDump::Reader) : CQL::SchemaDump::Inspector
      CQL::SchemaDump::PostgresInspector.new(reader)
    end
  end
end
