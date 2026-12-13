require "./dialect"
require "./sqlite_script"

module Expression
  # SQLite specific dialect implementation - optimized for performance
  class SqliteDialect < BaseDialect
    # Cache for frequently used SQLite-specific strings
    @@cached_strings = {
      "sqlite_integer_pk_autoincr"  => "INTEGER PRIMARY KEY AUTOINCREMENT",
      "sqlite_primary_key"          => " PRIMARY KEY",
      "sqlite_drop_index_prefix"    => "DROP INDEX IF EXISTS ",
      "sqlite_delete_from_prefix"   => "DELETE FROM ",
      "sqlite_rename_column_prefix" => "RENAME COLUMN ",
      "sqlite_add_column_prefix"    => "ADD COLUMN ",
    }

    # SQLite uses ? for all placeholders regardless of position
    def placeholder_format(param_index : Int32) : String
      "?"
    end

    # SQLITE_MAX_VARIABLE_NUMBER's default before SQLite 3.32 (32766 since), so older builds work too.
    def max_bind_params : Int32
      999
    end

    def structure_dump(uri : URI) : String
      ""
    end

    private STRUCTURE_QUERY = <<-SQL
      SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite!_%' ESCAPE '!'
      ORDER BY CASE type WHEN 'table' THEN 0 WHEN 'index' THEN 1 WHEN 'view' THEN 2 ELSE 3 END, rowid
      SQL

    # SQLite has no dump tool to run: the statements it keeps in `sqlite_master`, tables first, then
    # indexes, views and triggers.
    def structure_dump(schema : CQL::Schema) : String
      statements = schema.with_connection(&.query_all(STRUCTURE_QUERY, as: String))
      statements.join { |statement| "#{statement};\n" }
    end

    # Runs the file's statements one by one in a transaction.
    def structure_load(schema : CQL::Schema, path : String) : Nil
      statements = SqliteScript.statements(File.read(path))
      schema.transaction { statements.each { |statement| schema.exec(statement) } }
    end

    # SQLite AUTOINCREMENT requires the type to be INTEGER; any other key keeps its own type.
    def auto_increment_primary_key(column : CQL::BaseColumn, col_type : String, quote : Bool = false) : String
      if column.is_a?(CQL::PrimaryKey) && column.auto_increment?
        "#{ddl_name(column.name, quote)} #{@@cached_strings["sqlite_integer_pk_autoincr"]}"
      else
        "#{ddl_name(column.name, quote)} #{col_type}#{@@cached_strings["sqlite_primary_key"]}"
      end
    end

    # SQLite-specific implementations that differ from base
    def rename_column(table_name : String, old_name : String, new_name : String, column_type : String?) : String
      "#{@@cached_strings["sqlite_rename_column_prefix"]}#{old_name} TO #{new_name}"
    end

    def modify_column(table_name : String, column_name : String, column_type : String) : String
      workaround = <<-MSG
      Here's how you can change the data type of a column in SQLite:

        1. Create a new table with the desired schema.
        2. Copy data from the old table to the new table.
        3. Drop the old table.
        4. Rename the new table to the original table name.
      MSG

      raise CQL::SQLiteUnsupportedFeatureError.new("ALTER COLUMN syntax", workaround)
    end

    def drop_index(index_name : String, table_name : String) : String
      "#{@@cached_strings["sqlite_drop_index_prefix"]}#{index_name}"
    end

    def drop_foreign_key(table_name : String, constraint_name : String) : String
      workaround = <<-MSG
      Here is an example workflow:

        1. Create a new table without the foreign key.
        2. Copy data from the old table to the new table.
        3. Drop the old table.
        4. Rename the new table to the old table name.
      MSG

      raise CQL::SQLiteUnsupportedFeatureError.new("dropping foreign keys", workaround)
    end

    def rename_table(old_name : String, new_name : String) : String
      "ALTER TABLE #{old_name} RENAME TO #{new_name}"
    end

    REBUILD_WORKAROUND = <<-MSG
      SQLite changes a table's constraints, defaults and nullability only by rebuilding it:

        1. Create a new table with the desired schema.
        2. Copy data from the old table to the new table.
        3. Drop the old table.
        4. Rename the new table to the original table name.
      MSG

    def add_constraint(definition : String) : String
      raise CQL::SQLiteUnsupportedFeatureError.new("adding a constraint to an existing table",
        "For uniqueness, use add_index with unique: true.\n#{REBUILD_WORKAROUND}")
    end

    def drop_constraint(name : String, kind : CQL::ConstraintKind) : String
      raise CQL::SQLiteUnsupportedFeatureError.new("dropping a constraint", REBUILD_WORKAROUND)
    end

    def not_valid_constraint : String
      raise CQL::SQLiteUnsupportedFeatureError.new("adding a constraint without checking existing rows (validate: false)")
    end

    def validate_constraint(name : String) : String
      raise CQL::SQLiteUnsupportedFeatureError.new("validating a constraint after it was added")
    end

    def define_exclusion_constraint(constraint : CQL::ExclusionConstraint, quote : Bool = false) : String
      raise CQL::SQLiteUnsupportedFeatureError.new("exclusion constraints")
    end

    def change_default(column_name : String, default : DB::Any, expression : String? = nil) : String
      raise CQL::SQLiteUnsupportedFeatureError.new("changing a column's default", REBUILD_WORKAROUND)
    end

    def change_null(column_name : String, null : Bool, & : -> String) : String
      raise CQL::SQLiteUnsupportedFeatureError.new("changing whether a column allows NULL", REBUILD_WORKAROUND)
    end

    def rename_index(table_name : String, old_name : String, new_name : String) : String
      raise CQL::SQLiteUnsupportedFeatureError.new("renaming an index", "Drop the index and add it under the new name: remove_index, then add_index.")
    end

    # Table operations using cached strings
    def truncate_table(table_name : String) : String
      # SQLite doesn't have TRUNCATE, so we use DELETE FROM
      "#{@@cached_strings["sqlite_delete_from_prefix"]}#{table_name}"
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
      # SQLite requires parentheses around function expressions in DEFAULT: DEFAULT (datetime('now'))
      if timestamp_column && default_value.is_a?(String) && default_value.matches?(/\Adatetime\('[^']*'(?:, *'[^']*')*\)\z/)
        build_sql(128) do |str|
          str << column_name << " " << column_type
          str << " DEFAULT (" << default_value << ")"
          str << " NOT NULL" unless nullable
          str << " UNIQUE" if unique
        end
      else
        build_column_definition(column_name, column_type, default_value, nullable, unique)
      end
    end

    def add_column(column_definition : String, primary_key : Bool, current_time_default : Bool = false) : String
      # SQLite doesn't support adding a PRIMARY KEY constraint to an existing table
      if primary_key
        raise CQL::SQLiteUnsupportedFeatureError.new("adding a PRIMARY KEY constraint to an existing table")
      end
      # SQLite accepts it only while the table is empty; refusing always keeps a migration from passing in development
      # and failing on a production table that has rows
      if current_time_default
        raise CQL::SQLiteUnsupportedFeatureError.new("adding a column whose default is the current time",
          "Add the column without a default and backfill it with exec (UPDATE ... SET <column> = datetime('now')), " \
          "or rebuild the table with the column declared.")
      end

      "#{@@cached_strings["sqlite_add_column_prefix"]}#{column_definition}"
    end

    def drop_column(column_name : String) : String
      # SQLite prior to version 3.35.0 doesn't support DROP COLUMN directly
      # For compatibility, we return the standard syntax but include a warning
      # The workaround would be:
      #   1. Create a new table without the column.
      #   2. Copy data from the old table to the new table.
      #   3. Drop the old table.
      #   4. Rename the new table to the original table name.

      # We'll return the standard syntax for newer SQLite versions
      # but include a warning in the comment
      "DROP COLUMN #{column_name} /* Warning: Only works on SQLite 3.35.0+ */"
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
      # SQLite doesn't support adding foreign keys to existing tables
      workaround = <<-MSG
      Here is an example workflow:

        1. Create the new table with the foreign key.
        2. Copy data from the old table to the new table.
        3. Drop the old table.
        4. Rename the new table to the old table name.
      MSG
      raise CQL::SQLiteUnsupportedFeatureError.new("adding foreign keys to an existing table", workaround)
    end

    def define_foreign_key(fk : CQL::ForeignKey, quote : Bool = false) : String
      build_sql(256) do |str|
        fk.name.try { |name| str << "CONSTRAINT " << ddl_name(name, quote) << " " }
        str << "FOREIGN KEY (" << ddl_names(fk.columns, quote) << ")"
        str << " REFERENCES " << ddl_name(fk.references_table, quote)
        str << " (" << ddl_names(fk.references_columns, quote) << ")"
        str << " ON DELETE " << referential_action(fk.on_delete)
        str << " ON UPDATE " << referential_action(fk.on_update)
      end
    end

    def display_name : String
      "SQLite"
    end

    def supports_transactional_ddl? : Bool
      true
    end

    # SQLite transactions are always serializable, and may write.
    def transaction_modes_sql(isolation : CQL::IsolationLevel?, read_only : Bool) : String?
      raise CQL::DialectError.new(display_name, "read-only transactions") if read_only
      return if isolation.nil? || isolation.serializable?
      raise CQL::DialectError.new(display_name, "the #{isolation.to_sql.downcase} isolation level")
    end

    # BUSY, LOCKED and CONSTRAINT (a deferred foreign key) leave the transaction open and uncommitted; after IOERR,
    # FULL, CORRUPT or any other result a COMMIT that raised may be durable.
    def commit_refused?(error : Exception) : Bool
      {% if @top_level.has_constant?(:SQLite3) %}
        if error.is_a?(SQLite3::Exception)
          primary = LibSQLite3::Code.new(error.code & 0xff) # an extended code keeps its primary one in the low byte
          return primary.busy? || primary.locked? || primary.constraint?
        end
      {% end %}
      false
    end

    # SQLite reports every violation as SQLITE_CONSTRAINT (19; the driver does not ask for extended codes), so the
    # kind, table and columns come from the message: `UNIQUE constraint failed: users.email`,
    # `NOT NULL constraint failed: users.name`, `FOREIGN KEY constraint failed`, `CHECK constraint failed: chk_age`.
    def constraint_error(error : Exception) : CQL::ConstraintError?
      {% if @top_level.has_constant?(:SQLite3) %}
        return unless error.is_a?(SQLite3::Exception) && error.code & 0xff == 19
        message = error.message.to_s
        if match = message.match(/\A(UNIQUE|NOT NULL) constraint failed: (.+)\z/)
          kind = match[1] == "UNIQUE" ? CQL::ConstraintError::Kind::Unique : CQL::ConstraintError::Kind::NotNull
          return sqlite_constraint_on(kind, error, match[2])
        end
        return CQL::ConstraintError.build(:foreign_key, error) if message.starts_with?("FOREIGN KEY constraint failed")
        if match = message.match(/\ACHECK constraint failed: (.+)\z/)
          return CQL::ConstraintError.build(:check, error, constraint: match[1])
        end
      {% end %}
      nil
    end

    # `index 'name'` for an expression index, else `table.column, table.column`.
    private def sqlite_constraint_on(kind : CQL::ConstraintError::Kind, error : Exception, target : String) : CQL::ConstraintError
      if match = target.match(/\Aindex '(.+)'\z/)
        return CQL::ConstraintError.build(kind, error, constraint: match[1])
      end
      qualified = target.split(", ").map(&.split('.', 2))
      CQL::ConstraintError.build(kind, error, table: qualified.first.first, columns: qualified.map(&.last))
    end

    def format_json_text(column : String, path_placeholder : String) : String
      "CAST(json_extract(#{column}, #{path_placeholder}) AS TEXT)"
    end

    # json_extract turns JSON booleans into 1 and 0.
    def json_text_value(value : Expression::JsonEquals::Value) : String
      case value
      in true                   then "1"
      in false                  then "0"
      in String, Int64, Float64 then value.to_s
      end
    end

    def supports_row_locks? : Bool
      false
    end

    def format_lock(lock : Expression::RowLock) : String
      raise CQL::DialectError.new(display_name, "row locking (FOR UPDATE / FOR SHARE)", "SQLite serializes writers; use a transaction instead.")
    end

    def format_delete_using(target : String, using : String) : String
      raise CQL::DialectError.new(display_name, "DELETE ... USING", "Match the other table in a subquery: WHERE id IN (SELECT ...).")
    end

    def explain(sql : String, analyze : Bool) : String
      raise CQL::DialectError.new("SQLite", "EXPLAIN ANALYZE", "Use EXPLAIN without analyze, or run the query under a timer.") if analyze
      "EXPLAIN QUERY PLAN #{sql}"
    end

    # `EXPLAIN QUERY PLAN` rows are (id, parent, unused, detail).
    def format_plan_row(columns : Array(String)) : String
      columns.last
    end

    # SQLite rejects parentheses around compound members, so a grouped operand
    # becomes a derived table instead.
    def wrap_compound_operand(sql : String) : String
      "SELECT * FROM (#{sql})"
    end

    # SQLite requires a LIMIT before OFFSET, so use the "no limit" sentinel.
    def format_offset_only(offset : DB::Any) : String
      " LIMIT -1 OFFSET #{offset}"
    end

    def format_returning(columns : Array(String)) : String
      # SQLite doesn't support RETURNING clause before version 3.35.0
      if !columns.empty?
        # Only raise if columns are actually requested
        workaround = "Use a separate SELECT query after your operation to retrieve the data."
        raise CQL::SQLiteUnsupportedFeatureError.new("RETURNING clause (before SQLite 3.35.0)", workaround)
      end
      ""
    end

    def format_update_returning(columns : Array(String)) : String
      # SQLite doesn't support RETURNING clause before version 3.35.0
      if !columns.empty?
        # Only raise if columns are actually requested
        workaround = "Use a separate SELECT query after your UPDATE to retrieve the data."
        raise CQL::SQLiteUnsupportedFeatureError.new("UPDATE with RETURNING clause (before SQLite 3.35.0)", workaround)
      end
      ""
    end

    def format_delete_returning(columns : Array(String)) : String
      # SQLite doesn't support RETURNING clause before version 3.35.0
      if !columns.empty?
        # Only raise if columns are actually requested
        workaround = "Use a separate SELECT query before your DELETE to retrieve the data that will be deleted."
        raise CQL::SQLiteUnsupportedFeatureError.new("DELETE with RETURNING clause (before SQLite 3.35.0)", workaround)
      end
      ""
    end

    # Override boolean formatting for SQLite-specific format
    protected def format_boolean(value : Bool) : String
      # SQLite uses 1 and 0 for boolean values
      value ? "1" : "0"
    end

    # SQLite keeps what it is given whatever the declared digits, so the type stays as it is.
    def timestamp_type(column_type : String, precision : Int32?) : String
      column_type
    end

    # Declared `TIME`, which SQLite keeps as the text it is given.
    def time_of_day_type(precision : Int32?) : String
      "TIME"
    end

    def time_of_day_value_type : String
      "String"
    end

    def array_type(element_type : String) : String
      raise CQL::SQLiteUnsupportedFeatureError.new("array columns", "store the list as JSON (`json`) or in a table of its own")
    end

    # SQLite's collations (`NOCASE`, `RTRIM`, `BINARY`, or one the application registers) are bare names.
    def collated_type(column_type : String, collation : String) : String
      "#{column_type} COLLATE #{collation}"
    end

    # SQLite has no column comments: the comment stays in the schema declaration only.
    def comment_on_column(table : String, column : String, comment : String?) : String?
      nil
    end

    def create_view(name : String, query : String, or_replace : Bool = false) : String
      return super unless or_replace
      raise CQL::SQLiteUnsupportedFeatureError.new("CREATE OR REPLACE VIEW", "Drop the view first: drop_view, then create_view.")
    end

    protected def enum_types_unsupported : CQL::DialectError
      CQL::SQLiteUnsupportedFeatureError.new("enum types", ENUM_TYPE_WORKAROUND)
    end

    # SQLite cannot fill a stored column for the rows a table already has.
    def check_added_generated_column(stored : Bool) : Nil
      return unless stored
      raise CQL::SQLiteUnsupportedFeatureError.new("adding a stored generated column to an existing table", "Add it with stored: false.")
    end

    protected def extensions_unsupported : CQL::DialectError
      CQL::SQLiteUnsupportedFeatureError.new("extensions", EXTENSION_WORKAROUND)
    end

    protected def namespaces_unsupported : CQL::DialectError
      CQL::SQLiteUnsupportedFeatureError.new("schemas (namespaces)", NAMESPACE_WORKAROUND)
    end

    protected def materialized_views_unsupported : CQL::DialectError
      CQL::SQLiteUnsupportedFeatureError.new("materialized views", MATERIALIZED_VIEW_WORKAROUND)
    end

    # Nor table comments.
    def comment_on_table(table : String, comment : String?) : String?
      nil
    end

    # Returns the SQL function for the current timestamp (evaluated by database)
    def current_timestamp : String
      "datetime('now')"
    end

    def table_exists_query : String
      "SELECT count(*) FROM sqlite_master WHERE type='table' AND name=?"
    end

    def table_columns_query : String?
      "SELECT name FROM pragma_table_info(?)"
    end

    # The file the URL names, by the rule the driver opens it with.
    def database_admin(uri : URI) : CQL::DatabaseAdmin
      CQL::DatabaseAdmin::SqliteFile.new(URI.decode_www_form((uri.host || "") + uri.path))
    end

    def schema_inspector(reader : CQL::SchemaDump::Reader) : CQL::SchemaDump::Inspector
      CQL::SchemaDump::SqliteInspector.new(reader)
    end
  end
end
