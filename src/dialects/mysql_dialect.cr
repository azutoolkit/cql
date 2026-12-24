require "./dialect"

module Expression
  # MySQL specific dialect implementation - optimized for performance
  class MySqlDialect < BaseDialect
    # Cache for frequently used MySQL-specific strings
    @@cached_strings = {
      "mysql_auto_increment"    => " AUTO_INCREMENT",
      "mysql_drop_index_prefix" => "DROP INDEX ",
      "mysql_on_suffix"         => " ON ",
      "mysql_change_prefix"     => "CHANGE ",
      "mysql_modify_prefix"     => "MODIFY COLUMN ",
    }

    def display_name : String
      "MySQL"
    end

    MYSQL_DUPLICATE      = /\ADuplicate entry '.*' for key '(?:([^'.]+)\.)?([^']+)'\z/m
    MYSQL_FOREIGN_KEY    = /\ACannot (?:add or update a child|delete or update a parent) row: a foreign key constraint fails \(`[^`]*`\.`([^`]+)`, CONSTRAINT `([^`]+)`/
    MYSQL_NOT_NULL       = /\A(?:Column '([^']+)' cannot be null|Field '([^']+)' doesn't have a default value)\z/
    MYSQL_CHECK_VIOLATED = /\ACheck constraint '([^']+)' is violated\.?\z/

    # The `mysql` shard raises a bare `Exception` with the server's message and drops the error number, so the
    # kind comes from the message (MySQL 8 wording; `Duplicate entry ... for key 'table.index'`). A strict-mode
    # insert that leaves out a `NOT NULL` column without a default is a not-null violation too.
    def constraint_error(error : Exception) : CQL::ConstraintError?
      return unless error.class == ::Exception
      message = error.message.to_s
      if match = message.match(MYSQL_DUPLICATE)
        CQL::ConstraintError.build(:unique, error, constraint: match[2], table: match[1]?)
      elsif match = message.match(MYSQL_FOREIGN_KEY)
        CQL::ConstraintError.build(:foreign_key, error, constraint: match[2], table: match[1])
      elsif match = message.match(MYSQL_NOT_NULL)
        CQL::ConstraintError.build(:not_null, error, columns: [(match[1]? || match[2]).to_s])
      elsif match = message.match(MYSQL_CHECK_VIOLATED)
        CQL::ConstraintError.build(:check, error, constraint: match[1])
      end
    end

    # MySQL has no NULLS FIRST / LAST: a leading `expression IS NULL` term puts the NULLs where asked.
    def format_order_term(expression : String, direction : Expression::OrderDirection, nulls : Expression::NullsOrder?) : String
      term = "#{expression} #{direction}"
      return term unless nulls
      "#{expression} IS NULL #{nulls.first? ? "DESC" : "ASC"}, #{term}"
    end

    def format_json_text(column : String, path_placeholder : String) : String
      "JSON_UNQUOTE(JSON_EXTRACT(#{column}, #{path_placeholder}))"
    end

    def format_json_contains(column : String, placeholder : String) : String
      "JSON_CONTAINS(#{column}, #{placeholder})"
    end

    def format_geo_within(column : String, longitude : String, latitude : String, meters : String) : String
      point = "ST_GeomFromText(CONCAT('POINT(', #{longitude}, ' ', #{latitude}, ')'), 4326, 'axis-order=long-lat')"
      "ST_Distance_Sphere(#{column}, #{point}) <= #{meters}"
    end

    # MySQL has no FULL OUTER JOIN.
    def join_keyword(type : Expression::JoinType) : String
      raise CQL::DialectError.new(display_name, "FULL JOIN", "Combine a LEFT JOIN and a RIGHT JOIN with UNION.") if type.full?
      super
    end

    def excluded_reference(column : String) : String
      "VALUES(#{column})"
    end

    def format_default_values : String
      " () VALUES ()"
    end

    # MySQL has no DO NOTHING; assigning a key column to itself is the no-op idiom.

    def format_on_conflict_nothing(target : Array(String)) : String
      " ON DUPLICATE KEY UPDATE #{target.first} = #{target.first}"
    end

    def format_on_conflict_update(target : Array(String), assignments : Array(String)) : String
      " ON DUPLICATE KEY UPDATE #{assignments.join(", ")}"
    end

    def quote_identifier(name : String) : String
      "`#{name.includes?('`') ? name.gsub('`', "``") : name}`"
    end

    # MySQL uses ? for all placeholders regardless of position
    def placeholder_format(param_index : Int32) : String
      "?"
    end

    # SET TRANSACTION sets the next transaction's modes; inside a transaction MySQL refuses it.
    def transaction_modes_sql(isolation : CQL::IsolationLevel?, read_only : Bool) : String?
      set_transaction_sql(isolation, read_only)
    end

    def transaction_modes_before_begin? : Bool
      true
    end

    # The password goes in an option file that only its owner can read and that exists only while
    # mysqldump runs, never on the command line, which other users of the machine can see.
    def structure_dump(uri : URI) : String
      with_client("mysqldump", uri) do |first, last|
        run_dump("mysqldump", first + ["--no-data", "--skip-comments", "--compact"] + last)
      end
    end

    # The `mysql` client reads the file as its input. MySQL commits each DDL statement, so a load that fails
    # part way leaves what ran before.
    def structure_load(schema : CQL::Schema, path : String) : Nil
      uri = URI.parse(schema.adapter.driver_uri(schema.uri))
      File.open(path) do |file|
        with_client("mysql", uri) { |first, last| run_dump("mysql", first + last, input: file) }
      end
    end

    # `GET_LOCK(name, seconds)`: held by the connection until `RELEASE_LOCK` or its end; 1 taken, 0 timed out.
    # The name is shared by every database of the server.
    def session_lock_sql : String?
      "SELECT GET_LOCK(?, ?)"
    end

    def current_database_sql : String?
      "SELECT DATABASE()"
    end

    def session_unlock_sql : String?
      "SELECT RELEASE_LOCK(?)"
    end

    # Yields the options a MySQL tool takes first (the password's option file) and last (user, server,
    # database) for *uri*; the option file is gone when the block returns.
    private def with_client(tool : String, uri : URI, & : Array(String), Array(String) -> String) : String
      database = dump_database(uri)
      raise CQL::Error.new("#{tool} would read the database name #{database.inspect} as an option") if database.starts_with?('-')

      if password = uri.password.presence
        option_file = File.tempfile("cql-#{tool}", ".cnf") # created 0600
        write_password(option_file, password)
      end
      first = [] of String
      first << "--defaults-extra-file=#{option_file.path}" if option_file # read only as the first option
      last = [] of String
      uri.user.presence.try { |user| last << "--user=#{user}" }
      last.concat(server_options(uri))
      last << "--protocol=tcp" if uri.port # over the localhost socket, the tools ignore --port
      last << database
      yield first, last
    rescue ex : File::Error # the option file could not be written
      raise CQL::Error.new("#{tool} could not be run: #{ex.message}")
    ensure
      option_file.try { |file| File.delete?(file.path) }
    end

    # Writes *password* to *file* as a `[client]` option file, then closes it.
    private def write_password(file : File, password : String) : Nil
      file << "[client]\npassword=" << option_file_value(password) << '\n'
    ensure
      file.close
    end

    # *value* double-quoted, with the escapes MySQL option files read.
    private def option_file_value(value : String) : String
      %("#{value.gsub({'\\' => "\\\\", '"' => "\\\"", '\n' => "\\n", '\r' => "\\r", '\t' => "\\t"})}")
    end

    def auto_increment_primary_key(column : CQL::BaseColumn, col_type : String, quote : Bool = false) : String
      build_sql(64) do |str|
        str << ddl_name(column.name, quote) << " " << col_type << " PRIMARY KEY"
        str << @@cached_strings["mysql_auto_increment"] if column.auto_increment?
      end
    end

    # MySQL-specific implementations that differ from base
    # MySQL requires column type for CHANGE COLUMN syntax
    def rename_column(table_name : String, old_name : String, new_name : String, column_type : String?) : String
      unless column_type
        raise CQL::MySqlUnsupportedFeatureError.new("MySQL requires column type for CHANGE COLUMN. Please provide the column_type parameter.")
      end
      "#{@@cached_strings["mysql_change_prefix"]}#{old_name} #{new_name} #{column_type}"
    end

    def modify_column(table_name : String, column_name : String, column_type : String) : String
      "#{@@cached_strings["mysql_modify_prefix"]}#{column_name} #{column_type}"
    end

    # CHANGE and MODIFY COLUMN drop the DEFAULT, NOT NULL and AUTO_INCREMENT they do not restate; they keep indexes.
    def column_redefinition(type : String, definition : String, auto_increment : Bool) : String
      auto_increment ? "#{definition}#{@@cached_strings["mysql_auto_increment"]}" : definition
    end

    def drop_index(index_name : String, table_name : String) : String
      "#{@@cached_strings["mysql_drop_index_prefix"]}#{index_name}#{@@cached_strings["mysql_on_suffix"]}#{table_name}"
    end

    def drop_foreign_key(table_name : String, constraint_name : String) : String
      "DROP FOREIGN KEY #{constraint_name}"
    end

    def rename_table(old_name : String, new_name : String) : String
      "RENAME TABLE #{old_name} TO #{new_name}"
    end

    # MySQL keeps a unique constraint as an index. Checks are not written by CQL on MySQL (see
    # `define_check_constraint`), so none is dropped either; it has no exclusion constraints.
    def drop_constraint(name : String, kind : CQL::ConstraintKind) : String
      case kind
      in .unique?    then "DROP INDEX #{name}"
      in .check?     then raise CQL::MySqlUnsupportedFeatureError.new("CHECK constraints (Note: Supported in MySQL >= 8.0.16, but CQL avoids for broader compatibility)")
      in .exclusion? then raise CQL::MySqlUnsupportedFeatureError.new("exclusion constraints")
      end
    end

    # Foreign keys are always checked at each statement.
    def deferrable_constraint(mode : Symbol) : String
      raise CQL::MySqlUnsupportedFeatureError.new("deferrable foreign keys", "Leave out deferrable:.")
    end

    def not_valid_constraint : String
      raise CQL::MySqlUnsupportedFeatureError.new("adding a constraint without checking existing rows (validate: false)",
        "Leave out validate: false, or run SET FOREIGN_KEY_CHECKS = 0 around the statement yourself.")
    end

    def validate_constraint(name : String) : String
      raise CQL::MySqlUnsupportedFeatureError.new("validating a constraint after it was added")
    end

    def define_exclusion_constraint(constraint : CQL::ExclusionConstraint, quote : Bool = false) : String
      raise CQL::MySqlUnsupportedFeatureError.new("exclusion constraints")
    end

    # MODIFY COLUMN restates the whole column.
    def change_null(column_name : String, null : Bool, & : -> String) : String
      modify_column("", column_name, yield)
    end

    def rename_index(table_name : String, old_name : String, new_name : String) : String
      "ALTER TABLE #{table_name} RENAME INDEX #{old_name} TO #{new_name}"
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
      if timestamp_column && default_value.is_a?(String) && default_value.matches?(/\ANOW\([0-6]?\)\z/)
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

    # MySQL refuses one: "BLOB, TEXT, GEOMETRY or JSON column can't have a default value".
    def text_default? : Bool
      false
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

    # A functional key part stands in parentheses of its own.
    def index_expression(expression : String) : String
      "(#{expression})"
    end

    # MySQL has no partial indexes.
    def create_index_statement(index_name : String, table_name : String, keys : Array(String), unique : Bool, *,
                               if_not_exists : Bool = false, where : String? = nil, concurrently : Bool = false) : String
      if where
        raise CQL::MySqlUnsupportedFeatureError.new("a partial index (#{index_name} WHERE #{where})",
          "index the whole column, or a generated column that is NULL for the rows to leave out")
      end
      create_index(index_name, table_name, keys, unique)
    end

    # MySQL has no `CREATE INDEX IF NOT EXISTS`.
    def create_index_if_not_exists(
      index_name : String,
      table_name : String,
      columns : Array(String),
      unique : Bool,
    ) : String
      create_index(index_name, table_name, columns, unique)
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
      constraint_name = fk.constraint_name

      build_sql(256) do |str|
        str << "CONSTRAINT " << ddl_name(constraint_name, quote)
        str << " FOREIGN KEY (" << ddl_names(fk.columns, quote) << ")"
        str << " REFERENCES " << ddl_name(fk.references_table, quote)
        str << " (" << ddl_names(fk.references_columns, quote) << ")"
        str << " ON DELETE " << referential_action(fk.on_delete)
        str << " ON UPDATE " << referential_action(fk.on_update)
      end
    end

    # MySQL-specific constraint handling
    def define_check_constraint(constraint : CQL::CheckConstraint, quote : Bool = false) : String
      raise CQL::MySqlUnsupportedFeatureError.new("CHECK constraints (Note: Supported in MySQL >= 8.0.16, but CQL avoids for broader compatibility)")
    end

    # MySQL requires a LIMIT before OFFSET, so use the "no limit" sentinel.
    def format_offset_only(offset : DB::Any) : String
      " LIMIT 18446744073709551615 OFFSET #{offset}"
    end

    # MySQL has no RETURNING clause (MariaDB does), so `back(...)` is dropped here; callers check
    # `supports_returning?` and read the row back themselves.
    def format_returning(columns : Array(String)) : String
      ""
    end

    def format_update_returning(columns : Array(String)) : String
      ""
    end

    # MySQL's multi-table DELETE lists the target among the USING tables.
    def format_delete_using(target : String, using : String) : String
      " USING #{target}, #{using}"
    end

    def format_delete_returning(columns : Array(String)) : String
      ""
    end

    # MySQL also reads backslash escapes in a string literal, so a backslash is doubled and NUL written as `\0`.
    # Under `NO_BACKSLASH_ESCAPES` the stored default keeps both backslashes.
    protected def quote_string_literal(value : String) : String
      "'#{value.gsub({'\\' => "\\\\", '\'' => "''", '\0' => "\\0"})}'"
    end

    # CQL's timestamp on MySQL is `DATETIME(3)`; *precision* replaces the 3.
    def timestamp_type(column_type : String, precision : Int32?) : String
      precision ? "DATETIME(#{precision})" : column_type
    end

    def array_type(element_type : String) : String
      raise CQL::MySqlUnsupportedFeatureError.new("array columns", "store the list as JSON (`json`) or in a table of its own")
    end

    # MySQL has the type itself, so no check is needed.
    def enum_type(string_type : String, values : Array(String)) : String
      "ENUM(#{values.join(", ") { |value| quote_string_literal(value) }})"
    end

    def enum_check(column : String, values : Array(String)) : String?
      nil
    end

    def decimal_type(precision : Int32?, scale : Int32?) : String
      "DECIMAL#{decimal_size(precision, scale)}"
    end

    # MySQL refuses a default whose fractional digits differ from the column's.
    def current_timestamp(precision : Int32?) : String
      precision ? "NOW(#{precision})" : current_timestamp
    end

    # MySQL reads a collation as a bare name; `CQL::Column` has validated it.
    def collated_type(column_type : String, collation : String) : String
      "#{column_type} COLLATE #{collation}"
    end

    # MySQL keeps a column's comment in its definition.
    def commented_column(definition : String, comment : String) : String
      "#{definition} COMMENT #{quote_string_literal(comment)}"
    end

    def comment_on_column(table : String, column : String, comment : String?) : String?
      nil
    end

    # MySQL changes a column's comment by restating the column.
    def change_column_comment(table : String, column : String, comment : String?, & : -> String) : String?
      alter_table(table, modify_column("", column, yield))
    end

    def create_table_comment(comment : String) : String
      " COMMENT=#{quote_string_literal(comment)}"
    end

    protected def enum_types_unsupported : CQL::DialectError
      CQL::MySqlUnsupportedFeatureError.new("enum types", ENUM_TYPE_WORKAROUND)
    end

    protected def extensions_unsupported : CQL::DialectError
      CQL::MySqlUnsupportedFeatureError.new("extensions", EXTENSION_WORKAROUND)
    end

    protected def namespaces_unsupported : CQL::DialectError
      CQL::MySqlUnsupportedFeatureError.new("schemas (namespaces)", NAMESPACE_WORKAROUND)
    end

    protected def materialized_views_unsupported : CQL::DialectError
      CQL::MySqlUnsupportedFeatureError.new("materialized views", MATERIALIZED_VIEW_WORKAROUND)
    end

    # The comment is part of `CREATE TABLE`.
    def comment_on_table(table : String, comment : String?) : String?
      nil
    end

    # An empty comment is no comment on MySQL.
    def change_table_comment(table : String, comment : String?) : String?
      alter_table(table, "COMMENT = #{quote_string_literal(comment || "")}")
    end

    # Returns the SQL function for the current timestamp (evaluated by database)
    # NOW(3) includes millisecond precision
    def current_timestamp : String
      "NOW(3)"
    end

    def table_exists_query : String
      "SELECT count(*) FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name=?"
    end

    def table_columns_query : String?
      "SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name=?"
    end

    def database_exists_query : String
      "SELECT count(*) FROM information_schema.schemata WHERE schema_name = ?"
    end

    # MySQL drops a database whatever is connected to it, so *force* asks for nothing more.
    def drop_database_sql(name : String, force : Bool = false) : String
      "DROP DATABASE IF EXISTS #{quote_identifier(name)}"
    end

    def schema_inspector(reader : CQL::SchemaDump::Reader) : CQL::SchemaDump::Inspector
      CQL::SchemaDump::MysqlInspector.new(reader, self)
    end
  end
end
