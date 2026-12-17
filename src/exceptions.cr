require "levenshtein"
require "db"

module CQL
  # Base error class for all CQL exceptions
  # This class represents an error in the CQL library
  # It provides a message describing the error
  #
  # **Example** Raising an error
  #
  # ```
  # raise CQL::Error.new("Something went wrong")
  # ```
  class Error < Exception
  end

  # ========== Record Errors ==========

  # Raised when a record is invalid and cannot be saved
  # Contains detailed validation error information
  class RecordInvalid < Error
    # Store validation errors as an array (actual type will be Validations::Error)
    getter validation_errors : Array(NamedTuple(field: Symbol, message: String))?

    def initialize(message : String, @validation_errors : Array(NamedTuple(field: Symbol, message: String))? = nil)
      super(message)
    end

    def error_messages : Array(String)
      @validation_errors.try(&.map(&.[:message])) || [] of String
    end

    def error_fields : Array(Symbol)
      @validation_errors.try(&.map(&.[:field])) || [] of Symbol
    end
  end

  # Raised when a record cannot be saved for reasons other than validation errors
  class RecordNotSaved < Error
  end

  # Raised by `CQL::Promise#await(limit)` when the work has not finished in time; the work keeps running, and a
  # later `await` returns its result.
  class PromiseTimeout < Error
    getter timeout : Time::Span

    def initialize(@timeout : Time::Span)
      super("The promise did not finish within #{@timeout}; it keeps running, and a later await returns its result")
    end
  end

  # Raised when a statement that writes (INSERT, UPDATE, DELETE, DDL, a locking read) runs while writes are
  # prevented: inside `CQL.connected_to` a role other than `:writing`, or `CQL.while_preventing_writes`. The statement
  # was not sent. `operation` is the statement's kind, `role` the role the fiber was connected to (nil under
  # `while_preventing_writes` alone).
  class ReadOnlyError < Error
    getter operation : Symbol
    getter role : Symbol?

    def initialize(@operation : Symbol, @role : Symbol?)
      where = @role ? "connected to role :#{@role}" : "inside CQL.while_preventing_writes"
      super("Refused this #{@operation} statement: writes are prevented while #{where}. " \
            "Run it outside the block, or inside CQL.connected_to(role: :writing, prevent_writes: false)")
    end
  end

  # Raised by a `CQL::ShardedSource` for a statement it cannot place: no sharded table's key picks a shard, the fiber
  # is in no `CQL.connected_to(shard:)` and the source has no default shard. Nothing was sent.
  # A transaction picks its shard when it begins, before any statement in it: open it inside `connected_to(shard:)`.
  class ShardNotSelectedError < Error
    getter shards : Array(Symbol)

    def initialize(@shards : Array(Symbol), transaction : Bool = false)
      what = transaction ? "this transaction (it runs on one shard, chosen when it begins)" : "this statement"
      super("No shard selected for #{what}: run it inside CQL.connected_to(shard: ...) (one of " \
            "#{@shards.map { |shard| ":#{shard}" }.join(", ")}), or give the ShardedSource a default: shard")
    end
  end

  # Raised for a statement on a sharded table (`Table#shard_by`) whose WHERE does not pin its shard key to one shard
  # and that runs outside `CQL.connected_to(shard:)`. Nothing was sent. `shards` lists the shards it could reach
  # (every shard when the key is not constrained at all).
  class ShardKeyMissingError < Error
    getter table : Symbol
    getter column : Symbol
    getter shards : Array(Symbol)

    def initialize(@table : Symbol, @column : Symbol, @shards : Array(Symbol))
      reach = @shards.size > 1 ? "it could reach shards #{@shards.map { |shard| ":#{shard}" }.join(", ")}" : "its key is not given"
      super("Refused a statement on the sharded table :#{@table}: #{reach}. Filter by :#{@column} with one value " \
            "(or values on one shard), or run it inside CQL.connected_to(shard: ...)")
    end
  end

  # Raised when one statement or transaction would span shards: a statement whose sharded tables pick different
  # shards, one for a shard other than the `CQL.connected_to(shard:)` around it, or one inside a transaction that
  # began on another shard (CQL has no cross-shard transactions). Nothing was sent.
  class CrossShardError < Error
    getter expected : Symbol
    getter actual : Symbol

    def initialize(@expected : Symbol, @actual : Symbol, what : String? = nil)
      hint = what ? "" : " (open the transaction inside CQL.connected_to(shard: ...) for the shard it should run on)"
      what ||= "the transaction began on"
      super("Refused a statement for shard :#{@actual}: #{what} shard :#{@expected}, and CQL does not span shards " \
            "in one statement or transaction#{hint}")
    end
  end

  # Raised when a read-only record (read through `readonly`, or marked with `readonly!`) is saved, updated,
  # touched, deleted or restored.
  class ReadOnlyRecord < Error
  end

  # Raised when a strict record (`strict_loading`, `strict_loading_by_default`, `strict_loading!`) reads an
  # association that was not preloaded. `model` and `association` name it.
  class StrictLoadingViolationError < Error
    getter model : String
    getter association : String

    def initialize(@model : String, @association : String)
      super("#{@model} is strict loading, so its :#{@association} association must be preloaded " \
            "(preload(:#{@association})) or the record lifted with strict_loading!(false)")
    end
  end

  # Raised when a row of a single-table inheritance hierarchy names a class its relation cannot build: no subclass of
  # `model` has *value* as its `sti_name`, or the row is not one of the relation's class (a subclass's relation whose
  # `WHERE` on `column` was unscoped).
  class SubclassNotFound < Error
    getter model : String
    getter column : Symbol
    getter value : String

    # *outside* is true when *value* names a class of the hierarchy that is not *model* or a subclass of it.
    def initialize(@model : String, @column : Symbol, @value : String, outside : Bool = false)
      reason = outside ? "that row's class is not #{@model} or a subclass of it" : "no subclass of #{@model} has that sti_name"
      shown = @value.empty? ? "empty" : @value.inspect
      super("#{@model} cannot build a row whose #{@column} is #{shown}: #{reason}")
    end
  end

  # Raised when a record deleted with `delete!` (its id cleared) is saved, updated or touched: a save would insert
  # the row again. A soft-deleted record keeps its id and is not refused.
  class DestroyedRecord < Error
  end

  # Raised by `sole` and `find_sole_by` when more than one record matches.
  class SoleRecordExceeded < Error
  end

  # Raised when a record is not found
  class RecordNotFound < Error
  end

  # Raised by `find_signed!` for a signed id that was not signed with the model's secret, names another table or
  # purpose, or has expired.
  class InvalidSignature < Error
  end

  # Error raised when a record is not found with enhanced context
  class RecordNotFoundError < Error
    getter model_class : String
    getter id : DB::Any

    def initialize(@model_class : String, @id : DB::Any)
      super("Couldn't find #{@model_class} with id=#{@id}")
    end
  end

  # ========== Validation Errors ==========

  # Error raised when a validation fails
  class ValidationError < Error
    getter errors : Hash(String, Array(String))

    def initialize(@errors : Hash(String, Array(String)))
      message = "Validation failed: " + @errors.map do |field, messages|
        "#{field} #{messages.join(", ")}"
      end.join("; ")

      super(message)
    end
  end

  # ========== Connection Errors ==========

  # Error raised when a connection fails
  class ConnectionError < Error
    def initialize(message : String)
      super("Database connection error: #{message}")
    end
  end

  # ========== Dialect Errors ==========

  # Error class for dialect-specific errors
  class DialectError < Error
    getter dialect : String
    getter feature : String
    getter workaround : String?

    def initialize(@dialect : String, @feature : String, @workaround : String? = nil)
      message = "#{@dialect} does not support #{@feature}"
      message += "\n\nWorkaround:\n#{@workaround}" if @workaround
      super(message)
    end
  end

  # Error class specifically for SQLite unsupported features
  class SQLiteUnsupportedFeatureError < DialectError
    def initialize(feature : String, workaround : String? = nil)
      super("SQLite", feature, workaround)
    end
  end

  # Error class specifically for MySQL unsupported features
  class MySqlUnsupportedFeatureError < DialectError
    def initialize(feature : String, workaround : String? = nil)
      super("MySQL", feature, workaround)
    end
  end

  # ========== Active Record Errors ==========

  # Raised when an attribute operation fails
  class AttributeError < Error
    getter attribute_name : Symbol
    getter value : DB::Any?
    getter expected_type : String?

    def initialize(@attribute_name : Symbol, message : String, @value : DB::Any? = nil, @expected_type : String? = nil)
      full_message = "Attribute '#{@attribute_name}': #{message}"
      full_message += "\nValue: #{@value.inspect}" if @value
      full_message += "\nExpected type: #{@expected_type}" if @expected_type
      super(full_message)
    end
  end

  # Raised when a persistence operation fails
  class PersistenceError < Error
    getter operation : String
    getter model_class : String?

    def initialize(@operation : String, message : String, @model_class : String? = nil)
      full_message = "Persistence error during #{@operation}"
      full_message += " for #{@model_class}" if @model_class
      full_message += ": #{message}"
      super(full_message)
    end
  end

  # Raised when a callback fails or halts execution
  class CallbackError < Error
    getter callback_name : Symbol
    getter callback_type : Symbol

    def initialize(@callback_name : Symbol, @callback_type : Symbol, message : String)
      super("Callback #{@callback_type} '#{@callback_name}' failed: #{message}")
    end
  end

  # Raised when a query operation fails
  class QueryError < Error
    getter sql : String?
    getter params : Array(DB::Any)?

    def initialize(message : String, @sql : String? = nil, @params : Array(DB::Any)? = nil)
      full_message = "Query error: #{message}"
      if sql = @sql
        full_message += "\nSQL: #{sql}"
        full_message += "\nParams: #{@params.inspect}" if @params
      end
      super(full_message)
    end
  end

  # ========== Concurrency Errors ==========

  # Optimistic Lock Error - Raised when a concurrent update has occurred.
  # The message names the model and the versions, never the id: it ends up in logs, and a key can be a natural one.
  class OptimisticLockError < Error
    getter model_class : String?
    getter id : (DB::Any | UUID)?
    getter expected_version : Int32?
    getter actual_version : Int32?

    def initialize(
      message : String = "Record has been modified by another process",
      @model_class : String? = nil,
      @id : (DB::Any | UUID)? = nil,
      @expected_version : Int32? = nil,
      @actual_version : Int32? = nil,
    )
      full_message = message
      full_message += " (#{model_class})" if model_class
      full_message += "\nExpected version: #{expected_version}" if expected_version
      if actual_version
        full_message += expected_version ? ", actual: #{actual_version}" : "\nActual version: #{actual_version}"
      end
      super(full_message)
    end
  end

  # ========== Constraint Violations ==========

  # A statement the database refused over a constraint. Every engine's error carries one of the four names below,
  # so `rescue ex : CQL::RecordNotUnique` works on SQLite, MySQL, PostgreSQL and CockroachDB alike: CQL's native
  # PostgreSQL driver raises its own classes, which include them, and the other drivers' errors become a
  # `ConstraintError` with the driver's error as `cause`. Only these violations carry it, not every failed statement.
  module StatementInvalid
    abstract def message : String?

    # The constraint or index the database named, when it named one.
    abstract def constraint : String?

    # The table the database named, when it named one.
    abstract def table : String?
  end

  # A unique index, unique constraint or primary key already holds the value.
  module RecordNotUnique
    include StatementInvalid
  end

  # A foreign key refused the row: its parent does not exist, or it still has children.
  module InvalidForeignKey
    include StatementInvalid
  end

  # A `NOT NULL` column was given no value.
  module NotNullViolation
    include StatementInvalid
  end

  # A check constraint refused the row.
  module CheckViolation
    include StatementInvalid
  end

  # The error a dialect makes of a driver's constraint violation (`Dialect#constraint_error`); the message is the
  # database's, and the driver's error is the `cause`.
  abstract class ConstraintError < Error
    include StatementInvalid

    enum Kind
      Unique
      ForeignKey
      NotNull
      Check
    end

    # The kind of each SQLSTATE in class 23 that CQL names (PostgreSQL and CockroachDB).
    SQLSTATE_KINDS = {"23505" => Kind::Unique, "23503" => Kind::ForeignKey, "23502" => Kind::NotNull, "23514" => Kind::Check}

    getter constraint : String?
    getter table : String?
    # The columns the database named (SQLite's unique and not-null messages, MySQL's not-null one), else empty.
    getter columns : Array(String)

    abstract def kind : Kind

    def self.build(kind : Kind, cause : Exception, constraint : String? = nil, table : String? = nil,
                   columns : Array(String) = [] of String) : ConstraintError
      type = case kind
             in .unique?      then Unique
             in .foreign_key? then ForeignKey
             in .not_null?    then NotNull
             in .check?       then Check
             end
      type.new(cause.message, cause, constraint, table, columns)
    end

    protected def initialize(message : String?, cause : Exception, @constraint : String?, @table : String?, @columns : Array(String))
      super(message, cause)
    end

    class Unique < ConstraintError
      include RecordNotUnique

      def kind : Kind
        Kind::Unique
      end
    end

    class ForeignKey < ConstraintError
      include InvalidForeignKey

      def kind : Kind
        Kind::ForeignKey
      end
    end

    class NotNull < ConstraintError
      include NotNullViolation

      def kind : Kind
        Kind::NotNull
      end
    end

    class Check < ConstraintError
      include CheckViolation

      def kind : Kind
        Kind::Check
      end
    end
  end

  # ========== Transaction Errors ==========

  # Raised when a transaction operation fails
  class TransactionError < Error
    getter transaction_state : String?

    def initialize(message : String, @transaction_state : String? = nil)
      full_message = "Transaction error: #{message}"
      full_message += " (state: #{@transaction_state})" if @transaction_state
      super(full_message)
    end
  end

  # ========== Unknown Name Errors ==========

  class Schema
    # Raised for a schema that cannot do what was asked of it.
    class Error < CQL::Error; end
  end

  # :nodoc:
  # The parts every "no such name" message shares: the closest declared name and the list of what is declared.
  module UnknownName
    LISTED = 12
    # No identifier a database accepts is longer, and a name can come from a request (`order(params["sort"])`):
    # a longer one is cut in the message and gets no suggestion, so its size costs nothing.
    LONGEST = 64

    # " Did you mean :posts?", or nothing when no declared name is close.
    def self.suggestion(name : String, declared : Array(String)) : String
      return "" if name.empty? || name.size > LONGEST
      tolerance = name.size <= 4 ? 1 : {2, name.size // 3}.max # two edits cover swapped letters
      near = declared.select { |candidate| (candidate.size - name.size).abs <= tolerance }
      closest = Levenshtein.find(name, near, tolerance)
      closest ? " Did you mean :#{closest}?" : ""
    end

    # The name as a message shows it: whole, or its first `LONGEST` characters.
    def self.shown(name : String) : String
      name.size > LONGEST ? "#{name[0, LONGEST]}…" : name
    end

    # "It declares: a, b, c.", cut after `LISTED` names.
    def self.listing(declared : Array(String), kind : String) : String
      return "It declares no #{kind}." if declared.empty?
      shown = declared.first(LISTED).join(", ")
      rest = declared.size - LISTED
      "It declares: #{shown}#{rest > 0 ? " and #{rest} more" : ""}."
    end
  end

  # Raised when a schema is asked for a table it does not declare: by `schema.<name>`, `schema.fetch_table`,
  # `schema.alter`, the insert, update, delete and query builders, and by a model bound to such a table.
  # The message names the schema, the closest declared table, the declared tables and what to change.
  class UnknownTableError < Schema::Error
    getter table : String
    getter schema : String
    # The tables the schema does declare, sorted.
    getter declared : Array(String)

    def initialize(@table : String, @schema : String, declared : Array(String), model : String? = nil)
      @declared = declared.sort
      hints = "#{UnknownName.suggestion(@table, @declared)} #{UnknownName.listing(@declared, "tables")}"
      super(model ? bound_message(model, hints) : plain_message(hints))
    end

    private def plain_message(hints : String) : String
      shown = UnknownName.shown(@table)
      "Schema :#{@schema} declares no table :#{shown}.#{hints} Declare it with `table :#{shown}` in the schema, " \
      "or run the code that declares it (a migration's create_table) before this."
    end

    private def bound_message(model : String, hints : String) : String
      "#{model} is bound to table :#{UnknownName.shown(@table)} (db_context), which schema :#{@schema} does not " \
      "declare.#{hints} Declare the table in the schema, or correct the name in db_context."
    end
  end

  # Raised when a table is asked for a column it does not declare: by `table.<name>`, `table.fetch_column`,
  # the builders' `values`, `set`, `where` and `select`, and by a model given an attribute its table lacks.
  class UnknownColumnError < Error
    # What to do about a column a declared table lacks.
    DECLARE = "Declare it in the table block of the schema, or add it with add_column in a migration."
    # The same for a subquery or a CTE, whose columns are the ones it selects.
    SELECT = "Select it in the subquery or CTE that defines the table, or correct the name."

    getter column : String
    # The table, or for a query the tables, that were searched.
    getter table : String
    # The columns that are declared there, sorted.
    getter declared : Array(String)

    # *lead* opens the message ("Table :users declares"), *advice* closes it.
    def initialize(@column : String, @table : String, declared : Array(String),
                   lead : String = "Table :#{table} declares", advice : String = DECLARE)
      @declared = declared.sort
      super("#{lead} no column :#{UnknownName.shown(@column)}.#{UnknownName.suggestion(@column, @declared)} " \
            "#{UnknownName.listing(@declared, "columns")} #{advice}")
    end
  end

  # ========== Database Task Errors ==========

  # Raised by a task that destroys data (`CQL::Database.drop`) in a protected environment
  # (`CQL.config.protected_environments`, `["production"]` unless set).
  class ProtectedEnvironmentError < Error
    getter task : String
    getter environment : String

    def initialize(@task : String, @environment : String)
      super("#{@task} is refused in the #{@environment} environment, which is protected " \
            "(CQL.config.protected_environments). To run it anyway, set CQL_ALLOW_DESTRUCTIVE=1 for this one command.")
    end
  end

  # ========== Migration Errors ==========

  # Raised when a migration operation fails
  class MigrationError < Error
    getter migration_version : Int64?
    getter direction : String?

    def initialize(message : String, @migration_version : Int64? = nil, @direction : String? = nil)
      full_message = "Migration error"
      full_message += " (version: #{@migration_version})" if @migration_version
      full_message += " during #{@direction}" if @direction
      full_message += ": #{message}"
      super(full_message)
    end
  end

  # Raised when migrating one shard of a sharded schema fails (`cause` is the error). The shards migrated before it
  # keep what they applied; `Migrator#status` shows which shard is behind.
  class ShardMigrationError < MigrationError
    getter shard : Symbol

    def initialize(@shard : Symbol, cause : Exception)
      super("shard :#{@shard} failed, and the shards after it were not migrated (those before it keep what they " \
            "applied): #{cause.message}")
      @cause = cause
    end
  end

  # Raised by `Migrator#check_pending!` when loaded migrations are not applied. `pending` holds the version
  # and name of each, oldest first; `summary` is the message without the "Migration error" prefix.
  class PendingMigrationError < MigrationError
    getter pending : Array({Int64, String})
    getter summary : String

    def initialize(@pending : Array({Int64, String}))
      count = @pending.size == 1 ? "1 migration is" : "#{@pending.size} migrations are"
      names = @pending.join(", ") { |(version, name)| "#{name} (#{version})" }
      @summary = "#{count} pending: #{names}. Apply them with Migrator#up, or the migrate task."
      super(@summary)
    end
  end

  # Raised when a schema change is asked for its inverse and was not given what the inverse needs.
  # The message names the change and the argument that makes it reversible.
  class IrreversibleMigration < MigrationError
    def initialize(change : String, needs : String)
      super("#{change} cannot be reversed: #{needs}")
    end
  end
end
