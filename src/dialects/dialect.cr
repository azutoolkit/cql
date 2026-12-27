require "../constraint"
require "../database_admin"

module Expression
  # Handles general dialect-specific functionalities like placeholders and structure dumps.
  module GeneralDialect
    # Quotes an identifier (table, column or alias name) for this dialect,
    # doubling any embedded quote character. Only used when the schema opts in
    # with `quote_identifiers: true`.
    def quote_identifier(name : String) : String
      %("#{name.includes?('"') ? name.gsub('"', "\"\"") : name}")
    end

    # Formats a placeholder for prepared statements based on the dialect's syntax
    # and the parameter index
    abstract def placeholder_format(param_index : Int32) : String

    # The most parameters one prepared statement may bind. The protocols allow 65535, but the
    # `pg` shard writes the count as a signed Int16.
    def max_bind_params : Int32
      Int16::MAX.to_i32
    end

    # Whether INSERT can return the stored row (`INSERT ... RETURNING`), so it need not be read
    # back with a second statement.
    def supports_returning? : Bool
      false
    end

    # Whether DDL rolls back with its transaction, so a schema change can nest as a savepoint
    # without committing the enclosing transaction's work. Off unless a dialect opts in, so an
    # engine that commits DDL implicitly is never treated as atomic.
    def supports_transactional_ddl? : Bool
      false
    end

    # Whether a SELECT can lock the rows it reads (`Query#lock`, which raises when SQL is generated otherwise).
    def supports_row_locks? : Bool
      true
    end

    # The statement that holds migrators off until the transaction ends, binding the lock key; nil takes no lock.
    def migration_lock_sql : String?
      nil
    end

    # The query that takes a lock held by the connection until it is released or closed, for a database whose DDL
    # commits on its own: it binds the lock's name and the seconds to wait and answers 1 when taken,
    # 0 when the wait ran out. nil takes no such lock. A dialect sets this or `migration_lock_sql`, not both.
    def session_lock_sql : String?
      nil
    end

    # The query that answers the connection's current database, which names the session lock; nil reads none.
    def current_database_sql : String?
      nil
    end

    # The query that releases the lock `session_lock_sql` took, binding its name; it answers 1 when it was held.
    def session_unlock_sql : String?
      nil
    end

    # Reads the isolation level without taking a snapshot, before `migration_lock_sql` waits; nil reads none.
    def transaction_isolation_sql : String?
      nil
    end

    # The statement that sets the transaction's *isolation* level (the counterpart of `transaction_isolation_sql`,
    # which reads it) and makes it *read_only*; nil when *isolation* alone is already in effect. An override raises
    # `DialectError` for a mode it cannot set (`Schema#transaction` refuses a nil or blank one for *read_only*).
    def transaction_modes_sql(isolation : CQL::IsolationLevel?, read_only : Bool) : String?
      raise CQL::DialectError.new(display_name, "Schema#transaction(isolation:)") if isolation
      raise CQL::DialectError.new(display_name, "Schema#transaction(read_only:)") if read_only
    end

    # Whether `transaction_modes_sql` runs just before BEGIN on the transaction's connection instead of as its first
    # statement: a database whose statement sets the next transaction's modes refuses it inside one.
    def transaction_modes_before_begin? : Bool
      false
    end

    # Whether *error* means the database undid the whole transaction over a clash with a concurrent one, so
    # `Schema#retrying_transaction` runs it again. False unless a dialect knows such errors: any other would recur.
    def retryable_transaction_error?(error : Exception) : Bool
      false
    end

    # The `CQL::ConstraintError` a driver's constraint violation stands for, or nil for any other error (and for
    # errors that already carry the `CQL::StatementInvalid` names). `Execution.run` raises it in the driver's place.
    def constraint_error(error : Exception) : CQL::ConstraintError?
      nil
    end

    # Whether *error*, raised by COMMIT, surely means nothing committed (rollback hooks then run); false unless known.
    def commit_refused?(error : Exception) : Bool
      false
    end

    # Whether a migrator that waited for `migration_lock_sql` at *level* (as `transaction_isolation_sql` reads it)
    # sees what the holder committed.
    def migration_lock_isolation_safe?(level : String) : Bool
      true
    end

    # The name an unquoted *name* refers to in DDL: unchanged unless the database folds unquoted names.
    def fold_unquoted_name(name : String) : String
      name
    end

    # Reads the bound on lock waits, to restore once `migration_lock_sql` holds the lock; nil bounds no lock wait.
    def lock_timeout_sql : String?
      nil
    end

    # Sets the bound on lock waits until the transaction ends, binding whole milliseconds or what `lock_timeout_sql` read.
    def set_lock_timeout_sql : String?
      nil
    end

    # Whether *error* is a lock wait that outlasted the bound `set_lock_timeout_sql` set.
    def lock_timed_out?(error : Exception) : Bool
      false
    end

    # Dumps only the DB structure (no data) to a string
    # that can be executed by the database client
    abstract def structure_dump(uri : URI) : String

    # The structure of *schema*'s database, as SQL. By default what the dump tool prints for the schema's
    # URL; a dialect without a tool reads it through the schema's own connection.
    def structure_dump(schema : CQL::Schema) : String
      structure_dump(URI.parse(schema.adapter.driver_uri(schema.uri)))
    end

    # Runs the SQL file at *path* against *schema*'s database.
    def structure_load(schema : CQL::Schema, path : String) : Nil
      raise CQL::DialectError.new(display_name, "loading a structure file", "Run the file with the database's own client.")
    end

    # What a structure dump writes before the rows it adds after the tool's output. PostgreSQL: pg_dump
    # empties the search path for the rest of the file.
    def structure_rows_prelude : String
      ""
    end

    # A query that counts the tables in the current database (or schema) named by its one
    # parameter: 0 when there is none.
    abstract def table_exists_query : String

    # A query for the column names of the table named by its one parameter, in the current database (or
    # schema). nil, the default, for a dialect that cannot say.
    def table_columns_query : String?
    end

    # What creates and drops the database *uri* names. The default is a database on a server.
    def database_admin(uri : URI) : CQL::DatabaseAdmin
      CQL::DatabaseAdmin::Server.new(self, uri)
    end

    # The database *uri* names, as the driver reads it from the path: the `mysql` shard takes it as written.
    def database_name(uri : URI) : String
      uri.path.lstrip('/')
    end

    # The database a session connects to in order to create or drop another; empty for none (MySQL).
    def maintenance_database : String
      ""
    end

    # A query that counts the databases named by its one parameter.
    def database_exists_query : String
      raise CQL::DialectError.new(display_name, "asking whether a database exists")
    end

    def create_database_sql(name : String) : String
      "CREATE DATABASE #{quote_identifier(name)}"
    end

    # *force* ends the sessions connected to the database first, where the database can.
    def drop_database_sql(name : String, force : Bool = false) : String
      raise CQL::DialectError.new(display_name, "dropping a database others are connected to (force: true)", "Close those sessions first.") if force
      "DROP DATABASE IF EXISTS #{quote_identifier(name)}"
    end

    # The reader of this database's tables that `SchemaDump` writes a schema file from. A dialect
    # without one cannot be dumped.
    def schema_inspector(reader : CQL::SchemaDump::Reader) : CQL::SchemaDump::Inspector
      raise CQL::SchemaDump::Error.new("Unsupported adapter: #{display_name}")
    end

    # Generates the SQL fragment for defining an auto-incrementing primary key.
    abstract def auto_increment_primary_key(column : CQL::BaseColumn, col_type : String, quote : Bool = false) : String

    # Returns the SQL function name for the current timestamp used in default values.
    abstract def current_timestamp : String
  end

  # Handles Data Definition Language (DDL) operations like creating/altering tables and columns.
  module DdlDialect
    # Generates SQL to rename a column.
    abstract def rename_column(table_name : String, old_name : String, new_name : String, column_type : String?) : String

    # Generates SQL to modify a column's type.
    abstract def modify_column(table_name : String, column_name : String, column_type : String) : String

    # Generates SQL to drop an index.
    abstract def drop_index(index_name : String, table_name : String) : String

    # Generates SQL to drop a foreign key constraint.
    abstract def drop_foreign_key(table_name : String, constraint_name : String) : String

    # Generates SQL to rename a table.
    abstract def rename_table(old_name : String, new_name : String) : String

    # Generates SQL to truncate a table.
    abstract def truncate_table(table_name : String) : String

    # Generates the prefix for a CREATE TABLE statement.
    def create_table_prefix(table_name : String) : String
      "CREATE TABLE IF NOT EXISTS #{table_name}"
    end

    # Generates SQL to drop a table.
    def drop_table(table_name : String) : String
      "DROP TABLE IF EXISTS #{table_name}"
    end

    # Generates SQL to alter a table with a specific action.
    def alter_table(table_name : String, action : String) : String
      "ALTER TABLE #{table_name} #{action}"
    end

    # Generates SQL fragment for defining a column within a CREATE TABLE or ALTER TABLE statement.
    abstract def define_column(
      column_name : String,
      column_type : String,
      default_value : DB::Any?,
      nullable : Bool,
      unique : Bool,
      timestamp_column : Bool,
    ) : String

    # Generates SQL to drop a column from a table.
    abstract def drop_column(column_name : String) : String

    # Generates SQL to create an index.
    abstract def create_index(
      index_name : String,
      table_name : String,
      columns : Array(String),
      unique : Bool,
    ) : String

    # Generates SQL to add a foreign key constraint.
    abstract def add_foreign_key(
      constraint_name : String,
      table_name : String,
      columns : Array(String),
      references_table : String,
      references_columns : Array(String),
      on_delete : String,
      on_update : String,
    ) : String

    # Generates the SQL fragment for defining a foreign key constraint within a CREATE TABLE statement.
    abstract def define_foreign_key(fk : CQL::ForeignKey, quote : Bool = false) : String

    # Defines a unique constraint.
    abstract def define_unique_constraint(constraint : CQL::UniqueConstraint, quote : Bool = false) : String

    # Defines a primary key over several columns, as a table constraint.
    abstract def define_primary_key(columns : Array(Symbol), quote : Bool = false) : String

    # Defines a check constraint.
    abstract def define_check_constraint(constraint : CQL::CheckConstraint, quote : Bool = false) : String
  end

  # Handles Data Manipulation Language (DML) formatting specifics.
  module DmlDialect
    # Formats the RETURNING clause for general statements (often INSERT).
    abstract def format_returning(columns : Array(String)) : String

    # Formats the RETURNING clause specifically for UPDATE statements.
    abstract def format_update_returning(columns : Array(String)) : String

    # Formats the RETURNING clause specifically for DELETE statements.
    abstract def format_delete_returning(columns : Array(String)) : String
  end

  # Handles query-specific formatting, including conditions, operators, and functions.
  module QueryDialect
    # Formats the LIMIT and OFFSET clauses.
    def format_limit_offset(limit : DB::Any, offset : DB::Any?) : String
      offset ? " LIMIT #{limit} OFFSET #{offset}" : " LIMIT #{limit}"
    end

    # The statement that asks the database for its execution plan.
    def explain(sql : String, analyze : Bool) : String
      "EXPLAIN #{"ANALYZE " if analyze}#{sql}"
    end

    # One plan row (all columns as text) as a single line.
    def format_plan_row(columns : Array(String)) : String
      columns.join(" | ")
    end

    # How the incoming row's value of *column* is referenced in an upsert's update list.
    def excluded_reference(column : String) : String
      "EXCLUDED.#{column}"
    end

    # The row of an INSERT that names no column: every column takes its default.
    def format_default_values : String
      " DEFAULT VALUES"
    end

    def format_on_conflict_nothing(target : Array(String)) : String
      " ON CONFLICT (#{target.join(", ")}) DO NOTHING"
    end

    def format_on_conflict_update(target : Array(String), assignments : Array(String)) : String
      " ON CONFLICT (#{target.join(", ")}) DO UPDATE SET #{assignments.join(", ")}"
    end

    # Equality that ignores letter case, for `eq_ignore_case` and `uniqueness: {case_sensitive: false}`.
    def format_equal_ignore_case(column : String, placeholder : String) : String
      "LOWER(#{column}) = LOWER(#{placeholder})"
    end

    # Case-insensitive LIKE; databases without ILIKE compare lower-cased values.
    def format_ilike(column : String, placeholder : String) : String
      "LOWER(#{column}) LIKE LOWER(#{placeholder})"
    end

    def format_not_ilike(column : String, placeholder : String) : String
      "LOWER(#{column}) NOT LIKE LOWER(#{placeholder})"
    end

    # JSON path as the bound parameter the dialect's extract function expects.
    def json_path_param(path : Expression::JsonPath) : String
      path.segments.reduce("$") { |text, segment| segment.is_a?(Int32) ? "#{text}[#{segment}]" : "#{text}.#{segment}" }
    end

    # How a value compared against extracted JSON text is bound.
    def json_text_value(value : Expression::JsonEquals::Value) : String
      value.to_s
    end

    # The value at a JSON path, as text.
    def format_json_text(column : String, path_placeholder : String) : String
      raise CQL::DialectError.new(display_name, "JSON path comparison")
    end

    def format_json_contains(column : String, placeholder : String) : String
      raise CQL::DialectError.new(display_name, "JSON containment")
    end

    def format_geo_within(column : String, longitude : String, latitude : String, meters : String) : String
      raise CQL::DialectError.new(display_name, "geospatial distance filters")
    end

    # The product name used in error messages.
    def display_name : String
      self.class.name.split("::").last.chomp("Dialect")
    end

    def join_keyword(type : Expression::JoinType) : String
      " #{type.to_s.upcase} JOIN "
    end

    # One ORDER BY term: `expression ASC`, with `NULLS FIRST` / `NULLS LAST` when *nulls* is given.
    def format_order_term(expression : String, direction : Expression::OrderDirection, nulls : Expression::NullsOrder?) : String
      term = "#{expression} #{direction}"
      nulls ? "#{term} NULLS #{nulls.to_s.upcase}" : term
    end

    def format_distinct_on(columns : Array(String)) : String
      raise CQL::DialectError.new(display_name, "DISTINCT ON", "Use a window function (ROW_NUMBER() OVER (PARTITION BY ...)) and keep row number 1.")
    end

    # The USING clause of a DELETE from *target* that joins *using*.
    def format_delete_using(target : String, using : String) : String
      " USING #{using}"
    end

    # `/*+ hint hint */ ` after `SELECT` (MySQL optimizer hints; a comment to a database that does not read them).
    def format_optimizer_hints(hints : Array(String)) : String
      "/*+ #{hints.join(" ")} */ "
    end

    # ` /* comment */` after the statement.
    def format_annotation(comment : String) : String
      " /* #{comment} */"
    end

    # Trailing row-lock clause (FOR UPDATE / FOR SHARE ...).
    def format_lock(lock : Expression::RowLock) : String
      wait = case lock.wait
             in .wait?        then ""
             in .skip_locked? then " SKIP LOCKED"
             in .no_wait?     then " NOWAIT"
             end
      " FOR #{lock.mode.to_s.upcase}#{wait}"
    end

    # Groups a set operation operand that has its own ORDER BY / LIMIT or is itself
    # a set operation.
    def wrap_compound_operand(sql : String) : String
      "(#{sql})"
    end

    # Formats an OFFSET clause that has no accompanying LIMIT.
    # PostgreSQL accepts a bare OFFSET; dialects that require a LIMIT override this.
    def format_offset_only(offset : DB::Any) : String
      " OFFSET #{offset}"
    end

    # Formats the LIKE operator.
    abstract def format_like(column : String, placeholder : String) : String

    # Formats the NOT LIKE operator.
    abstract def format_not_like(column : String, placeholder : String) : String

    # Formats the IS NULL condition.
    abstract def format_is_null(column : String) : String

    # Formats the IS NOT NULL condition.
    abstract def format_is_not_null(column : String) : String

    # Formats the COUNT aggregate function.
    abstract def format_count(column : String) : String

    # Formats the MAX aggregate function.
    abstract def format_max(column : String) : String

    # Formats the MIN aggregate function.
    abstract def format_min(column : String) : String

    # Formats the AVG aggregate function.
    abstract def format_avg(column : String) : String

    # Formats the SUM aggregate function.
    abstract def format_sum(column : String) : String
  end

  # Shared implementation helpers for common dialect patterns
  module DialectHelpers
    # Runs a database's dump or client tool, reading *input* when given, and returns what it printed. Raises `CQL::Error` with the
    # tool's error output when it exits unsuccessfully.
    protected def run_dump(command : String, args : Array(String), env : Process::Env = nil, input : Process::Stdio = Process::Redirect::Close) : String
      output = IO::Memory.new
      error = IO::Memory.new
      status = Process.run(command, args, env: env, input: input, output: output, error: error)
      raise CQL::Error.new("#{command} failed: #{error.to_s.strip}") unless status.success?
      output.to_s
    rescue ex : IO::Error
      raise CQL::Error.new("#{command} could not be run: #{ex.message}")
    end

    # The database *uri* names, for a dump tool's command line.
    protected def dump_database(uri : URI) : String
      uri.path.lchop('/').presence || raise CQL::Error.new("The database URL names no database to dump")
    end

    # `--host` and `--port` options for the server in *uri*, when it names one.
    protected def server_options(uri : URI) : Array(String)
      options = [] of String
      uri.hostname.presence.try { |host| options << "--host=#{host}" }
      uri.port.try { |port| options << "--port=#{port}" }
      options
    end

    # Efficient string building with pre-allocated capacity
    protected def build_sql(initial_capacity : Int32 = 256, &)
      String.build(initial_capacity) do |str|
        yield str
      end
    end

    # Format default values efficiently with proper escaping
    protected def format_default_value(value : DB::Any?) : String?
      return if value.nil?

      case value
      when String
        quote_string_literal(value)
      when Bool
        # Let subclasses override boolean representation
        format_boolean(value)
      when Time
        # Let subclasses override time representation
        format_time(value)
      when Nil
        "NULL"
      else
        # Numbers and other types can be used as-is
        value.to_s
      end
    end

    # *value* as a string literal in DDL, where it cannot be bound: single-quoted, quotes doubled.
    protected def quote_string_literal(value : String) : String
      "'#{value.gsub('\'', "''")}'"
    end

    # Default boolean formatting - subclasses can override
    protected def format_boolean(value : Bool) : String
      value ? "TRUE" : "FALSE"
    end

    # *value* in UTC, the zone bound `Time` parameters are sent in
    protected def format_time(value : Time) : String
      "'#{value.to_utc.to_s("%Y-%m-%d %H:%M:%S.%L")}'"
    end

    # Common column definition building pattern
    protected def build_column_definition(
      column_name : String,
      column_type : String,
      default_value : DB::Any?,
      nullable : Bool,
      unique : Bool,
    ) : String
      build_sql(128) do |str|
        str << column_name << " " << column_type

        if formatted_default = format_default_value(default_value)
          str << " DEFAULT " << formatted_default
        end

        str << " NOT NULL" unless nullable
        str << " UNIQUE" if unique
      end
    end

    # Common index creation pattern
    protected def build_create_index(
      index_name : String,
      table_name : String,
      columns : Array(String),
      unique : Bool,
      if_not_exists : Bool = false,
      where : String? = nil,
      concurrently : Bool = false,
    ) : String
      build_sql(128) do |str|
        str << "CREATE "
        str << "UNIQUE " if unique
        str << "INDEX "
        str << "CONCURRENTLY " if concurrently
        str << "IF NOT EXISTS " if if_not_exists
        str << index_name << " ON " << table_name
        str << " (" << columns.join(", ") << ")"
        str << " WHERE " << where if where
      end
    end
  end

  # Base abstract class for all dialects, combining role-based modules.
  abstract class BaseDialect
    include GeneralDialect
    include DdlDialect
    include DmlDialect
    include QueryDialect
    include DialectHelpers

    # Common aggregate function implementations that most dialects share
    def format_count(column : String) : String
      "COUNT(#{column})"
    end

    def format_max(column : String) : String
      "MAX(#{column})"
    end

    def format_min(column : String) : String
      "MIN(#{column})"
    end

    def format_avg(column : String) : String
      "AVG(#{column})"
    end

    def format_sum(column : String) : String
      "SUM(#{column})"
    end

    # *sum*, the SUM of an integer column, as an integer that reads as `Int64`.
    def integer_sum(sum : String) : String
      sum
    end

    # *average*, the AVG of an integer column, as a number that reads as `Float64`.
    def float_average(average : String) : String
      average
    end

    # Common condition implementations
    def format_like(column : String, placeholder : String) : String
      "#{column} LIKE #{placeholder}"
    end

    def format_not_like(column : String, placeholder : String) : String
      "#{column} NOT LIKE #{placeholder}"
    end

    # The clause after a LIKE whose pattern escapes its wildcards with *escape*.
    def format_like_escape(escape : Char) : String
      " ESCAPE '#{escape}'"
    end

    def format_is_null(column : String) : String
      "#{column} IS NULL"
    end

    def format_is_not_null(column : String) : String
      "#{column} IS NOT NULL"
    end

    # Common constraint implementations
    def define_primary_key(columns : Array(Symbol), quote : Bool = false) : String
      "PRIMARY KEY (#{ddl_names(columns, quote)})"
    end

    def define_unique_constraint(constraint : CQL::UniqueConstraint, quote : Bool = false) : String
      build_sql(64) do |str|
        constraint.name.try { |name| str << "CONSTRAINT " << ddl_name(name, quote) << " " }
        str << "UNIQUE (" << ddl_names(constraint.columns, quote) << ")"
      end
    end

    # *condition* is SQL written by the schema's author and goes into the statement as it is.
    def define_check_constraint(constraint : CQL::CheckConstraint, quote : Bool = false) : String
      build_sql(128) do |str|
        constraint.name.try { |name| str << "CONSTRAINT " << ddl_name(name, quote) << " " }
        str << "CHECK (" << constraint.condition << ")"
      end
    end

    # A name in DDL built from a schema object: quoted when the schema quotes its identifiers.
    protected def ddl_name(identifier, quote : Bool) : String
      quote ? quote_identifier(identifier.to_s) : identifier.to_s
    end

    protected def ddl_names(identifiers : Enumerable, quote : Bool) : String
      identifiers.join(", ") { |identifier| ddl_name(identifier, quote) }
    end

    # ON DELETE / ON UPDATE rule as SQL: `:set_null` is `SET NULL`.
    protected def referential_action(rule) : String
      rule.to_s.upcase.gsub("_", " ")
    end

    # Generates the ALTER TABLE action that adds a column, from its `define_column` definition.
    # *current_time_default* tells a dialect that cannot fill existing rows with the current time to refuse.
    def add_column(column_definition : String, primary_key : Bool, current_time_default : Bool = false) : String
      "ADD COLUMN #{column_definition}#{" PRIMARY KEY" if primary_key}"
    end

    # The ALTER TABLE action that adds a constraint from its `define_*_constraint` definition.
    def add_constraint(definition : String) : String
      "ADD #{definition}"
    end

    # What follows a foreign key that is checked at commit (`:deferred`) or at each statement unless a
    # transaction defers it (`:immediate`).
    def deferrable_constraint(mode : Symbol) : String
      " DEFERRABLE INITIALLY #{mode.to_s.upcase}"
    end

    # What follows a constraint that is added without checking the rows the table holds.
    def not_valid_constraint : String
      " NOT VALID"
    end

    # The ALTER TABLE action that checks the rows of a constraint added without validation.
    def validate_constraint(name : String) : String
      "VALIDATE CONSTRAINT #{name}"
    end

    # Defines an exclusion constraint. *definition* is SQL written by the schema's author and goes into
    # the statement as it is.
    def define_exclusion_constraint(constraint : CQL::ExclusionConstraint, quote : Bool = false) : String
      raise CQL::DialectError.new(display_name, "exclusion constraints")
    end

    # The ALTER TABLE action that drops a check, unique or exclusion constraint.
    def drop_constraint(name : String, kind : CQL::ConstraintKind) : String
      "DROP CONSTRAINT #{name}"
    end

    # The whole statement that drops constraint *name* of *table_name*: `ALTER TABLE` with `drop_constraint`.
    def drop_constraint_statement(table_name : String, name : String, kind : CQL::ConstraintKind) : String
      alter_table(table_name, drop_constraint(name, kind))
    end

    # The ALTER TABLE action that sets a column's default, or drops it when *default* is nil.
    # *expression* is SQL to use in place of the literal (the dialect's current-time call).
    def change_default(column_name : String, default : DB::Any, expression : String? = nil) : String
      value = expression || format_default_value(default)
      value ? "ALTER COLUMN #{column_name} SET DEFAULT #{value}" : "ALTER COLUMN #{column_name} DROP DEFAULT"
    end

    # The ALTER TABLE action that allows (*null*) or refuses NULL. The block gives the column's whole
    # definition, for a dialect whose statement restates it.
    def change_null(column_name : String, null : Bool, & : -> String) : String
      "ALTER COLUMN #{column_name} #{null ? "DROP" : "SET"} NOT NULL"
    end

    # The statement that renames an index. *old_name* may carry its schema; an index keeps its schema.
    def rename_index(table_name : String, old_name : String, new_name : String) : String
      "ALTER INDEX #{old_name} RENAME TO #{new_name}"
    end

    # The statement that gives *value* to the rows whose column is NULL. *value* is written as a literal,
    # escaped like a column default, because DDL scripts carry no parameters.
    def fill_nulls(table_name : String, column_name : String, value : DB::Any, expression : String? = nil) : String
      "UPDATE #{table_name} SET #{column_name} = #{expression || format_default_value(value) || "NULL"} WHERE #{column_name} IS NULL"
    end

    # What `rename_column` and `modify_column` take after the column name: its *type*, as they change only that.
    # A dialect whose statement replaces the whole column takes its *definition* (type, DEFAULT, NOT NULL) instead.
    def column_redefinition(type : String, definition : String, auto_increment : Bool) : String
      type
    end

    # Whether a `TEXT` column takes a literal default.
    def text_default? : Bool
      true
    end

    # The SQL type of a column declared with *size*: VARCHAR takes it as its length, other types ignore it.
    def sized_type(column_type : String, size : Int32?) : String
      return column_type unless size && column_type.starts_with?("VARCHAR")
      "VARCHAR(#{size})"
    end

    # The type of a timestamp column keeping *precision* fractional digits; nil keeps the dialect's default.
    def timestamp_type(column_type : String, precision : Int32?) : String
      precision ? "#{column_type}(#{precision})" : column_type
    end

    # The type of a timestamp kept with its time zone. Only PostgreSQL and CockroachDB have one; elsewhere
    # it is the database's one timestamp type.
    def zoned_timestamp_type(column_type : String, precision : Int32?) : String
      timestamp_type(column_type, precision)
    end

    # The type of a time of day keeping *precision* fractional digits.
    def time_of_day_type(precision : Int32?) : String
      precision ? "TIME(#{precision})" : "TIME"
    end

    # The name of the Crystal type a time of day is read as: the time since midnight.
    def time_of_day_value_type : String
      "Time::Span"
    end

    # The type of an array of *element_type*.
    def array_type(element_type : String) : String
      raise CQL::DialectError.new(display_name, "array columns", "store the list as JSON (`json`) or in a table of its own")
    end

    # The type of a column held to *values*: the string type, with `enum_check` holding it to the list.
    def enum_type(string_type : String, values : Array(String)) : String
      string_type
    end

    # The condition that holds *column* (already quoted) to *values*; nil where the type itself does.
    def enum_check(column : String, values : Array(String)) : String?
      "#{column} IN (#{values.join(", ") { |value| quote_string_literal(value) }})"
    end

    ENUM_TYPE_WORKAROUND = "Use enum_column :name, values: [...], which keeps the list with the column."

    # Creates a type that holds one of *values*, written as escaped literals.
    def create_enum(name : String, values : Array(String)) : String
      raise enum_types_unsupported
    end

    def drop_enum(name : String) : String
      raise enum_types_unsupported
    end

    # Adds *value* to an enum type: last, or before or after a value the type holds.
    def add_enum_value(name : String, value : String, before : String? = nil, after : String? = nil) : String
      raise enum_types_unsupported
    end

    def rename_enum_value(name : String, from : String, to : String) : String
      raise enum_types_unsupported
    end

    # The type of a column of the enum type *name* (already quoted).
    def enum_type_name(name : String) : String
      raise enum_types_unsupported
    end

    protected def enum_types_unsupported : CQL::DialectError
      CQL::DialectError.new(display_name, "enum types", ENUM_TYPE_WORKAROUND)
    end

    # What follows a generated column's type: the expression it is computed from, kept in the row
    # (*stored*) or computed when read.
    def generated_column(expression : String, stored : Bool) : String
      "GENERATED ALWAYS AS (#{expression}) #{stored ? "STORED" : "VIRTUAL"}"
    end

    # Whether `ALTER TABLE ... ADD COLUMN` takes a generated column of this kind; raises where it does not.
    def check_added_generated_column(stored : Bool) : Nil
    end

    EXTENSION_WORKAROUND = "Extensions are PostgreSQL's: leave the call out for this database."
    NAMESPACE_WORKAROUND = "CREATE SCHEMA is PostgreSQL's and CockroachDB's: here, use another database."

    # Enables the extension *name* (not quoted yet); enabling one that is enabled changes nothing.
    def enable_extension(name : String) : String
      raise extensions_unsupported
    end

    def disable_extension(name : String) : String
      raise extensions_unsupported
    end

    protected def extensions_unsupported : CQL::DialectError
      CQL::DialectError.new(display_name, "extensions", EXTENSION_WORKAROUND)
    end

    # Creates a namespace (`CREATE SCHEMA`) for tables, types and views; *name* is already quoted.
    def create_namespace(name : String) : String
      raise namespaces_unsupported
    end

    def drop_namespace(name : String) : String
      raise namespaces_unsupported
    end

    protected def namespaces_unsupported : CQL::DialectError
      CQL::DialectError.new(display_name, "schemas (namespaces)", NAMESPACE_WORKAROUND)
    end

    # The type of an exact decimal column: `NUMERIC`, `NUMERIC(precision)` or `NUMERIC(precision, scale)`.
    def decimal_type(precision : Int32?, scale : Int32?) : String
      "NUMERIC#{decimal_size(precision, scale)}"
    end

    protected def decimal_size(precision : Int32?, scale : Int32?) : String
      return "" unless precision
      scale ? "(#{precision}, #{scale})" : "(#{precision})"
    end

    # The current-time call for a timestamp column of *precision*; most dialects have one call for all.
    def current_timestamp(precision : Int32?) : String
      current_timestamp
    end

    # *column_type* compared and sorted by *collation*, a name `CQL::Column` has validated. Quoted, as
    # PostgreSQL folds a bare name to lower case and `"C"` is not `c`.
    def collated_type(column_type : String, collation : String) : String
      "#{column_type} COLLATE #{quote_identifier(collation)}"
    end

    # A column definition that carries its comment, for the dialects that keep it there.
    def commented_column(definition : String, comment : String) : String
      definition
    end

    # The statement that changes the comment of an existing column (nil removes it). The block gives the
    # column's definition after its name, for the dialects that restate the column to change it.
    def change_column_comment(table : String, column : String, comment : String?, & : -> String) : String?
      comment_on_column(table, column, comment)
    end

    # What `CREATE TABLE` carries after its closing parenthesis for the table's comment, on the dialects
    # that keep it there.
    def create_table_comment(comment : String) : String
      ""
    end

    # The statement that changes the comment of an existing table (nil removes it); nil where there is
    # none to run.
    def change_table_comment(table : String, comment : String?) : String?
      comment_on_table(table, comment)
    end

    # The statement that sets a table's comment (nil removes it), for the dialects that keep comments
    # apart from the definition; nil where there is none to run.
    def comment_on_table(table : String, comment : String?) : String?
      "COMMENT ON TABLE #{table} IS #{comment ? quote_string_literal(comment) : "NULL"}"
    end

    MATERIALIZED_VIEW_WORKAROUND = "Use a plain view (create_view), or a table that the application fills from the query."

    # Creates a view. *query* is SQL written by the schema's author and goes into the statement as it is.
    def create_view(name : String, query : String, or_replace : Bool = false) : String
      "CREATE #{"OR REPLACE " if or_replace}VIEW #{name} AS #{query}"
    end

    def drop_view(name : String) : String
      "DROP VIEW #{name}"
    end

    # Creates a view whose rows are stored; without *with_data* it is empty until its first refresh.
    def create_materialized_view(name : String, query : String, with_data : Bool = true) : String
      raise materialized_views_unsupported
    end

    def refresh_materialized_view(name : String, concurrently : Bool = false) : String
      raise materialized_views_unsupported
    end

    def drop_materialized_view(name : String) : String
      raise materialized_views_unsupported
    end

    protected def materialized_views_unsupported : CQL::DialectError
      CQL::DialectError.new(display_name, "materialized views", MATERIALIZED_VIEW_WORKAROUND)
    end

    # The statement that sets a column's comment (nil removes it), for the dialects that keep comments
    # apart from the definition; nil where there is no such statement.
    def comment_on_column(table : String, column : String, comment : String?) : String?
      "COMMENT ON COLUMN #{table}.#{column} IS #{comment ? quote_string_literal(comment) : "NULL"}"
    end

    # The SQL standard's `SET TRANSACTION`, for the dialects whose `transaction_modes_sql` it is.
    protected def set_transaction_sql(isolation : CQL::IsolationLevel?, read_only : Bool) : String?
      modes = [] of String
      isolation.try { |level| modes << "ISOLATION LEVEL #{level.to_sql}" }
      modes << "READ ONLY" if read_only
      "SET TRANSACTION #{modes.join(", ")}" unless modes.empty?
    end

    # Whether the database builds or drops an index without blocking writes only when asked to
    # (`CONCURRENTLY`), which it refuses inside a transaction. False where every build is what it is.
    def concurrent_index? : Bool
      false
    end

    # An index key that is an expression, as it stands among the keys.
    def index_expression(expression : String) : String
      expression
    end

    # `CREATE INDEX` with everything an index can say. *keys* are quoted columns and expressions, *where*
    # the condition of a partial index. A plain index goes through `create_index` /
    # `create_index_if_not_exists`, so a dialect that overrides those keeps its statement.
    def create_index_statement(index_name : String, table_name : String, keys : Array(String), unique : Bool, *,
                               if_not_exists : Bool = false, where : String? = nil, concurrently : Bool = false) : String
      concurrently &&= concurrent_index?
      unless where || concurrently
        return if_not_exists ? create_index_if_not_exists(index_name, table_name, keys, unique) : create_index(index_name, table_name, keys, unique)
      end
      build_create_index(index_name, table_name, keys, unique, if_not_exists, where, concurrently)
    end

    # `DROP INDEX` that does not block writes, where the database has a word for it.
    def drop_index_concurrently(index_name : String, table_name : String) : String
      drop_index(index_name, table_name)
    end

    # Generates SQL to create an index that is skipped when it already exists.
    def create_index_if_not_exists(
      index_name : String,
      table_name : String,
      columns : Array(String),
      unique : Bool,
    ) : String
      build_create_index(index_name, table_name, columns, unique, if_not_exists: true)
    end
  end
end
