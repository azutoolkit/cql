require "./executor"
require "./operation_kind"
# Standard Lib
require "db"
require "uri"
require "log"
require "file_utils" # For Dir.mkdir_p
require "json"

# Internal CQL Entry Point
require "./exceptions"
require "./cql"
require "./pool_stats"
require "./connection_source"
require "./routed_source"
require "./sharded_source"
require "./sharding/router"
require "./binding"
require "./rollback_hooks"
require "./database_objects"

module CQL
  # The `Schema` class represents a database schema.
  #
  # This class provides methods to build and manage a database schema, including
  # creating tables, executing SQL statements, and generating queries.
  #
  # **Example** Creating a new schema
  # ```
  # AcmeDB = CQL::Schema.define(:acme_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./db/acme.db") do
  #   table :users do
  #     primary :id, Int64, auto_increment: true
  #     column :name, String
  #     column :email, String
  #   end
  # end
  # ```
  #
  # **Example** Executing a SQL statement
  # ```
  # schema.exec("CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT)")
  # ```
  #
  # **Example** Creating a new query
  # ```
  # query = schema.query
  # ```
  class Schema
    include Executor
    include DatabaseObjects

    Log = CQL::ConfiguredLog

    # Also declared in `src/exceptions.cr`, which is loaded first and needs it for `CQL::UnknownTableError`.
    class Error < CQL::Error; end

    class InvalidURIError < Error; end

    class VersionConflictError < Error; end

    class ConnectionError < Error; end

    # - **@return** [Symbol] the name of the schema
    getter name : Symbol

    # - **@return** [String] the URI of the database: the string given, or for a schema with a `source:` the crystal-db-safe
    #   form of it (`ConnectionSource#database_uri`, e.g. without the engine's pool options)
    @uri : String?

    def uri? : String?
      @uri
    end

    def uri : String
      @uri || raise Error.new("Declaration-only schema has no database URI")
    end

    getter binding : Binding?

    # - **@return** [String] the version of the schema
    getter version : String

    # - **@return** [Adapter] the database adapter (default: `Adapter::SQLite`)
    getter adapter : Adapter = Adapter::SQLite

    # - **@return** [Bool] whether generated SQL quotes table, column and alias
    #   names (opt-in; needed for reserved words such as `order` or `group`).
    #   Applies to queries, DML and the DDL of `build`, migrations and `alter`.
    #   Index and constraint names must be plain identifiers either way.
    getter quote_identifiers : Bool = false

    # - **@return** [Hash(Symbol, Table)] the tables in the schema
    getter tables : Hash(Symbol, Table) = {} of Symbol => Table

    # - **@return** [ConnectionSource] where connections and transactions come from:
    #   crystal-db's pool by default, or any other source (e.g. `Postgres::EngineSource`)
    getter source : ConnectionSource

    # Connection pool occupancy, read without checking out a connection.
    # All zeros before the first query when the pool was opened with `initial_pool_size=0`.
    def pool_stats : PoolStats
      @source.pool_stats
    rescue # a stats read must never take the caller down (dashboards poll it)
      PoolStats.new(0, 0, 0, 0)
    end

    # :nodoc:
    getter seed_blocks : Array(-> Nil) = [] of -> Nil

    # Registers a block that fills the database with the rows it starts with. `schema.database.seed` runs
    # every registered block, in order, in one transaction; `schema.database.setup` does so for a database
    # that had no migration applied.
    #
    # ```
    # AppDB.seeds { Role.create!(name: "admin") }
    # ```
    def seeds(&block : -> Nil) : Nil
      @seed_blocks << block
    end

    # Closes the connection source (the pool); later statements fail.
    def close : Nil
      @source.close
    end

    # :nodoc:
    # One entry of a fiber's transaction stack: the transaction and the rollback hooks of the work done in it.
    record TransactionFrame, transaction : DB::Transaction, rollback_hooks : RollbackHooks

    # Fiber-local transaction stacks: each fiber's entered transactions (and savepoints), innermost last.
    # A frame's rollback hooks are only touched by the fiber that owns the stack.
    class TransactionState
      getter fiber_transactions = {} of Fiber => Array(TransactionFrame)
      getter fiber_mutex = CQL::Compat::Mutex.new
      getter fibers_in_transaction = Atomic(Int32).new(0)
    end

    @transaction_state = TransactionState.new
    # Replaced whole on each `shard_by`, so a statement reads it without a lock.
    @shard_keys = {} of Symbol => Sharding::Key
    @shard_keys_mutex = CQL::Compat::Mutex.new

    # Mirrors `@transaction_state.fiber_transactions.size`: queries skip the mutex only while no fiber has a transaction open

    # Creates a new expression generator for thread-safe SQL generation.
    # Each call returns a fresh Generator instance to avoid state corruption
    # when multiple fibers generate SQL concurrently.
    #
    # - **@return** [Expression::Generator] a new generator instance
    #
    # **Example**
    # ```
    # gen = schema.new_generator
    # sql, params = schema.query.from(:users).to_sql(gen)
    # ```
    def new_generator : Expression::Generator
      Expression::Generator.new(@adapter, @quote_identifiers)
    end

    # Returns a generator for SQL expression building.
    # **DEPRECATED**: Use `new_generator` instead for thread-safe SQL generation.
    # This method creates a new generator each time to prevent concurrent access issues.
    @[Deprecated("Use new_generator for thread-safe SQL generation")]
    def gen : Expression::Generator
      new_generator
    end

    # Whether the running fiber has a transaction (or savepoint) open on this schema.
    def in_transaction? : Bool
      !active_frame.nil?
    end

    # Gets the active connection for the current fiber, if any.
    # Used internally for transaction support.
    private def active_connection : DB::Connection?
      active_transaction.try(&.connection)
    end

    private def active_transaction : DB::Transaction?
      active_frame.try(&.transaction)
    end

    # The frame of the fiber's innermost transaction still open; any closed by hand (`tx.commit`/`tx.rollback`)
    # are skipped, so work falls back to the enclosing transaction rather than leaving it.
    private def active_frame : TransactionFrame?
      return if @transaction_state.fibers_in_transaction.get.zero? # this fiber's own push is already visible, so 0 means it has none
      @transaction_state.fiber_mutex.synchronize do
        @transaction_state.fiber_transactions[Fiber.current]?.try { |stack| stack.reverse_each.find { |frame| !frame.transaction.closed? } }
      end
    end

    # The innermost open frame, as `active_frame`, once the hooks of savepoints the block released by hand above it
    # (closed frames on its connection) were handed down to it in stack order: hooks keep running newest first.
    private def settled_frame : TransactionFrame?
      return if @transaction_state.fibers_in_transaction.get.zero?
      @transaction_state.fiber_mutex.synchronize do
        stack = @transaction_state.fiber_transactions[Fiber.current]? || return
        open_index = stack.rindex { |frame| !frame.transaction.closed? } || return
        target = stack[open_index]
        (open_index + 1...stack.size).each do |index|
          released = stack[index]
          next unless released.transaction.connection.same?(target.transaction.connection)
          released.rollback_hooks.hand_to(target.rollback_hooks)
        end
        target
      end
    end

    # Pushes *tx*, with the *rollback_hooks* of the work done in it, onto the fiber's transaction stack for the
    # block and pops it afterwards.
    private def with_active_transaction(tx : DB::Transaction, rollback_hooks : RollbackHooks, &)
      fiber = Fiber.current
      @transaction_state.fiber_mutex.synchronize do
        (@transaction_state.fiber_transactions[fiber] ||= [] of TransactionFrame).push(TransactionFrame.new(tx, rollback_hooks))
        @transaction_state.fibers_in_transaction.set(@transaction_state.fiber_transactions.size)
      end
      popped = false
      begin
        yield
      ensure
        # Pops once: crystal-db's COMMIT runs while a `return` or `break` unwinds the block, and its error runs this again.
        @transaction_state.fiber_mutex.synchronize { pop_frame(fiber) } unless popped
        popped = true # ameba:disable Lint/UselessAssign (read by this ensure's second run)
      end
    end

    private def pop_frame(fiber : Fiber) : Nil
      stack = @transaction_state.fiber_transactions[fiber]
      stack.pop
      @transaction_state.fiber_transactions.delete(fiber) if stack.empty?
      @transaction_state.fibers_in_transaction.set(@transaction_state.fiber_transactions.size)
    end

    # The fiber's open transactions on *connection*: a savepoint begun on it now is nested in each of them.
    private def open_transactions_on(connection : DB::Connection) : Array(DB::Transaction)
      @transaction_state.fiber_mutex.synchronize do
        @transaction_state.fiber_transactions[Fiber.current].compact_map do |frame|
          frame.transaction if frame.transaction.connection.same?(connection) && !frame.transaction.closed?
        end
      end
    end

    # Builds a new schema.
    #
    # - **@param** name [Symbol] the name of the schema
    # - **@param** uri [String] the URI of the database
    # - **@param** adapter [Adapter] the database adapter
    # - **@param** version [String] the version of the schema (default: "1.0")
    # - **@param** quote_identifiers [Bool] whether generated SQL quotes identifiers (default: false)
    # - **@param** source [ConnectionSource] where connections come from (default: crystal-db's pool opened from the URI)
    # - **@yield** the block runs with the schema as its receiver, so `table` declares a table
    # - **@return** [Schema] the built schema
    #
    # **Example**
    # ```
    # AcmeDB = CQL::Schema.define(:acme_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./db/acme.db") do
    #   table :users do
    #     primary :id, Int64, auto_increment: true
    #     column :name, String
    #     column :email, String
    #   end
    # end
    # ```
    def self.define(name : Symbol, uri : String? = nil, adapter : Adapter = Adapter::SQLite, version : String = "1.0", quote_identifiers : Bool = false, source : ConnectionSource? = nil, &)
      schema = new(name, uri, adapter, version, quote_identifiers, source)
      with schema yield
      schema
    end

    # Initializes a new schema.
    #
    # - **@param** name [Symbol] the name of the schema
    # - **@param** uri [String] the URI of the database
    # - **@param** adapter [Adapter] the database adapter
    # - **@param** version [String] the version of the schema (default: "1.0")
    #
    # **Example** Initializing a new schema
    # ```
    # schema = CQL::Schema.new(:acme_db, "sqlite3://./db/acme.db", CQL::Adapter::SQLite)
    # ```
    #
    # **Example** Running on the native PostgreSQL engine's pool
    # ```
    # engine = CQL::Postgres::AsyncEngine.connect("postgres://app@db/app?pool_size=10")
    # schema = CQL::Schema.new(:app, "postgres://app@db/app", CQL::Adapter::Postgres,
    #   source: CQL::Postgres::EngineSource.new(engine))
    # ```
    def initialize(@name : Symbol, @uri : String?, @adapter : Adapter, @version : String = "1.0", @quote_identifiers : Bool = false, source : ConnectionSource? = nil)
      validate_uri! if @uri
      if source && (declared = source.adapter) && declared != @adapter
        raise ArgumentError.new("the connection source speaks #{declared}, the schema uses #{@adapter} (build the engine with adapter: to match)")
      end
      @source = source || (@uri ? DatabaseSource.new(open_database) : UnboundSource.new)
      @uri = source.database_uri(@uri.not_nil!) if source && @uri # `uri` names the same server; the source's own options stay out of it
    end

    def bind(target : Binding) : Schema
      target.schema(self)
    end

    def bind(target : DB::Database | DB::Connection | DB::Transaction) : Schema
      bind(Binding.new(target))
    end

    # :nodoc: Complete declaration copy; query-only Column#copy_to is deliberately different.
    def copy_for_binding(binding : Binding) : Schema
      copy = Schema.new(@name, @uri, @adapter, @version, @quote_identifiers, source: binding.source)
      copy.attach_binding(binding)
      @tables.each { |name, table| copy.tables[name] = table.copy_declaration(copy) }
      copy.seed_blocks.concat(@seed_blocks)
      copy
    end

    protected def attach_binding(@binding : Binding) : Nil
      @transaction_state = @binding.not_nil!.transaction_state
    end

    private def open_database : DB::Database
      url = URI.parse(@adapter.driver_uri(@uri.not_nil!))
      if @adapter.postgres_compatible? && url.query_params.has_key?("query_timeout") &&
         (reason = CQL::Postgres::Driver.unread_query_timeout(url.scheme.to_s))
        CQL.config.effective_logger.warn { reason }
      end
      DB.open(url)
    end

    def dialect
      @adapter.dialect
    end

    # What the live database holds (tables, columns, indexes, keys), read from its catalog on each call.
    def database : Database
      Database.new(self)
    end

    # Validates the database URI format
    private def validate_uri!
      uri = URI.parse(@uri.not_nil!)
      raise InvalidURIError.new("Invalid database URI format") unless uri.scheme && uri.path

      case uri.scheme
      when "sqlite3"
        # Valid SQLite URI
      when "postgres", "postgresql"
        raise InvalidURIError.new("Missing host in PostgreSQL URI") unless postgres_host?(uri)
      when "mysql"
        raise InvalidURIError.new("Missing host in MySQL URI") unless uri.host.presence
      when "cockroachdb"
        raise InvalidURIError.new("Missing host in CockroachDB URI") unless postgres_host?(uri)
      else
        raise InvalidURIError.new("Unsupported database type: #{uri.scheme}")
      end
    rescue URI::Error
      raise InvalidURIError.new("Invalid URI format")
    end

    # The PostgreSQL driver's fallbacks for an empty host: a Unix-socket directory in `?host=`, then PGHOST.
    private def postgres_host?(uri : URI) : Bool
      !!(uri.host.presence || uri.query_params["host"]?.presence || ENV["PGHOST"]?.presence)
    end

    # Builds the schema. This method creates the tables in the schema.
    #
    # **Example**
    #
    # ```
    # schema.build
    # ```
    def build
      ddl_transaction { @tables.each_value(&.create!) }
    end

    # Executes a SQL statement.
    #
    # - **@param** sql [String] the SQL statement to execute
    #
    # **Example**
    # ```
    # schema.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)")
    # ```
    def exec(sql : String)
      Execution.run(self, sql, [] of DB::Any, OperationKind.of(sql), track: false) { |connection| connection.exec(sql) }
    end

    # :nodoc:
    # Runs a change to the database that is not a change to a table (`CQL::DatabaseObjects`).
    def database_change(action : Expression::DatabaseAction) : Nil
      exec(action.accept(new_generator))
    end

    # Yields the fiber's transaction connection, or else one pooled connection, to pin statements to it with `using(connection)`
    # (e.g. inside a transaction started on that connection).
    def with_connection(&)
      @source.validate!
      if connection = active_connection
        yield connection
      else
        @source.pick(nil).using_connection { |pooled| yield pooled }
      end
    end

    # :nodoc:
    def route(operation : Symbol, sql : String) : Symbol?
      @source.role_for(operation, sql)
    end

    # :nodoc:
    def exec_query(role : Symbol?, & : DB::Connection -> _)
      @source.validate!
      if connection = active_connection
        yield connection
      else
        @source.pick(role).using_connection { |pooled| yield pooled }
      end
    end

    # :nodoc:
    def database_name : Symbol?
      @name
    end

    # Declares *table* sharded by *column*: on a `CQL::ShardedSource`, a statement on it runs on the shard *strategy*
    # gives for the key in its WHERE (or its inserted rows). `Table#shard_by` in a table block says the same.
    #
    # ```
    # AppDB.shard_by :orders, :tenant_id, CQL::Sharding::Hash.new(%i[s0 s1])
    # ```
    #
    # The table and its *column* must be declared (in a table block, `shard_by` goes after the column), and on a
    # `CQL::ShardedSource` every shard of *strategy* must be one of the source's.
    def shard_by(table : Symbol, column : Symbol, strategy : Sharding::Strategy) : Nil
      fetch_table(table).fetch_column(column)
      register_shard_key(table, column, strategy)
    end

    # :nodoc:
    def register_shard_key(table : Symbol, column : Symbol, strategy : Sharding::Strategy) : Nil
      if source = @source.as?(ShardedSource)
        unknown = strategy.shards - source.shards
        raise ArgumentError.new("The strategy for :#{table} names shards the source lacks: #{unknown.join(", ")}") unless unknown.empty?
      end
      @shard_keys_mutex.synchronize { @shard_keys = @shard_keys.merge({table => Sharding::Key.new(column, strategy)}) }
    end

    # The key *table* is sharded by, or nil for a table that is not sharded.
    def shard_key(table : Symbol) : Sharding::Key?
      @shard_keys[table]?
    end

    # :nodoc:
    def shard_name : Symbol?
      @source.as?(ShardedSource).try(&.current_shard?)
    end

    def exec_query(& : DB::Connection -> _)
      @source.validate!
      # Performance monitoring will be handled by individual query methods
      # that call this method, as we don't have access to SQL/params here
      if conn = active_connection
        yield conn
      else
        @source.pick(nil).using_connection do |db_conn|
          yield db_conn
        end
      end
    end

    # Creates a new query for the schema.
    #
    # - **@return** [Query] the new query
    #
    # **Example**
    # ```
    # query = schema.query
    # ```
    def query
      Query.new(self)
    end

    # Creates a new insert query for the schema.
    # - **@return** [Insert] the new insert query
    # **Example**
    # ```
    # insert = schema.insert
    # ```
    def insert
      Insert.new(self)
    end

    # Creates a new update query for the schema.
    # - **@return** [Update] the new update query
    # **Example**
    # ```
    # update = schema.update
    # ```
    def update
      Update.new(self)
    end

    # Creates a new delete query for the schema.
    # - **@return** [Delete] the new delete query
    # **Example**
    # ```
    # delete = schema.delete
    # ```
    def delete
      Delete.new(self)
    end

    # Executes a block within a database transaction.
    # - **@yield** [DB::Transaction] the transaction object
    # - **@return** [Nil] the result of the block
    # **Example**
    # ```
    # schema.transaction do |tx|
    #   cnn = tx.connection
    #   cnn.exec("INSERT INTO users (name) VALUES (?)", "John")
    #   cnn.exec("UPDATE accounts SET balance = balance - 100 WHERE user_id = ?", 1)
    # end
    # ```
    #
    # Called inside another transaction on the same fiber, it runs as a SAVEPOINT
    # on that transaction's connection.
    #
    # Publishes `Telemetry::TransactionEvent`s to `Telemetry.subscribe_transactions`
    # subscribers. A manual `tx.rollback` followed by a normal return still
    # reports Commit, since CQL cannot see it.
    #
    # Its rollback hooks (`on_rollback`; `alter` restores the table declarations it changed) run when the block raises,
    # `DB::Rollback` included, or COMMIT fails with an error `Dialect#commit_refused?` accepts (also while a `return` or
    # `break` leaves the block); not when the block ended the transaction, or one it is nested in, itself (`tx.commit`,
    # `tx.rollback`), nor after a COMMIT whose outcome is unknown (a lost reply).
    # A savepoint that commits leaves them to the enclosing transaction.
    #
    # *isolation* runs the transaction at that level (`transaction(isolation: :serializable) { }`), and *read_only*
    # has the database refuse its writes to permanent tables, a guard against accidental writes, not access control.
    # A dialect that cannot honour them raises `DialectError`, and a nested call raises `ArgumentError`, before
    # anything begins.
    def transaction(*, isolation : IsolationLevel? = nil, read_only : Bool = false, &)
      @source.validate!
      parent = settled_frame
      before_begin, after_begin = transaction_mode_statements(isolation, read_only, nested: !parent.nil? || @source.is_a?(BorrowedTransactionSource))
      observer = Telemetry.begin_transaction(@adapter, !parent.nil?)
      rollback_hooks = RollbackHooks.new
      enclosing = parent.try { |frame| open_transactions_on(frame.transaction.connection) }
      left = raised = failed = false
      open_transaction(parent, before_begin) do |tx|
        after_begin.try { |sql| tx.connection.unprepared.exec(sql) } # bypasses Execution, so telemetry sees no user statement
        with_active_transaction(tx, rollback_hooks) do
          yield tx # Yield the transaction object itself, block can get connection via tx.connection if needed
        rescue ex
          # Once the block left (`return`, `break`), crystal-db commits while it unwinds, and COMMIT's error lands here.
          raised = true unless left
          observer.try &.failed(ex)
          raise ex
        ensure
          # The block ended this transaction, or one it is nested in, itself (`commit`, `rollback`): its work was kept.
          rollback_hooks.hand_to(parent.try(&.rollback_hooks)) if !left && ended?(tx, enclosing)
          left = true
        end
      end
    rescue ex : DB::Rollback
      # DB::Rollback should be caught silently by the outer source transaction
      # and perform the rollback without propagating the exception further.
      # We log it for debugging, but don't convert to ConnectionError.
      Log.warn { "Transaction rolled back via DB::Rollback: #{ex.message}" }
    rescue ex
      failed = true
      # Not the block's error: COMMIT (or a savepoint's RELEASE) failed. Undo only what the database surely did not keep.
      rollback_hooks.try &.run if !raised && dialect.commit_refused?(ex)
      observer.try &.failed(ex)
      raise ex
    ensure
      rollback_hooks.try &.run if raised
      observer.try &.finish # before the commit callbacks, so their time is not the transaction's
      # This COMMIT made the work durable: not a savepoint, nor a transaction inside one the caller lent.
      rollback_hooks.try &.committed if !raised && !failed && parent.nil? && !@source.is_a?(BorrowedTransactionSource)
      # Hooks still pending belong to work that was kept (committed, or left by a `return` from the block).
      rollback_hooks.try &.hand_to(parent.try(&.rollback_hooks))
    end

    # Whether *tx*, or one of the *enclosing* transactions open when it began, was ended (`commit`, `rollback`).
    private def ended?(tx : DB::Transaction, enclosing : Array(DB::Transaction)?) : Bool
      tx.closed? || !!enclosing.try(&.any?(&.closed?))
    end

    # Crystal consults `method_missing` before it casts a symbol to an enum, so `isolation: :serializable` lands here.
    def transaction(*, isolation : Symbol, read_only : Bool = false, &)
      level = IsolationLevel.parse?(isolation.to_s) || raise ArgumentError.new(
        "unknown isolation level #{isolation.inspect}; use :read_uncommitted, :read_committed, :repeatable_read or :serializable")
      transaction(isolation: level, read_only: read_only) { |tx| yield tx }
    end

    # :nodoc:
    # Runs the block in a transaction, a savepoint inside an open one, as `transaction` does. On a lent
    # connection with no transaction of this schema's open, the block runs as is: the caller may have begun
    # a transaction there, which only they can nest in (bind the transaction object for savepoints).
    def atomically(&) : Nil
      if settled_frame || @source.begins_transactions?
        transaction { yield }
      else
        @source.validate!
        yield
      end
    end

    def transaction(tx : DB::Transaction, &)
      @source.validate!
      raise CQL::Error.new("Transaction is closed") if tx.closed?
      # Not this schema's transaction to commit or roll back: rollback hooks go to the enclosing one when *tx* runs on
      # its connection, and are dropped otherwise.
      shared = settled_frame.try { |frame| frame.rollback_hooks if frame.transaction.connection.same?(tx.connection) }
      with_active_transaction(tx, shared || RollbackHooks.new) do
        yield tx # Yield the transaction object itself, block can get connection via tx.connection if needed
      end
    end

    # Nested calls open a SAVEPOINT on the outer transaction's connection.
    private def open_transaction(parent : TransactionFrame?, before_begin : String?, &)
      if parent
        parent.transaction.transaction { |tx| yield tx }
      else
        pin = @source.pin_transaction
        begin
          source = @source.pick(pin.try(&.role))
          if before_begin
            source.transaction(before_begin) { |tx| yield tx }
          else
            source.transaction { |tx| yield tx }
          end
        ensure
          @source.unpin_transaction(pin) if pin
        end
      end
    end

    # The statement setting *isolation* and *read_only*, as {before BEGIN, first in the transaction}, where the
    # dialect takes it. A savepoint runs in the modes of the transaction it is in.
    private def transaction_mode_statements(isolation : IsolationLevel?, read_only : Bool, nested : Bool) : {String?, String?}
      return {nil, nil} unless isolation || read_only
      raise_nested_modes(isolation, read_only) if nested
      strategy = dialect
      sql = strategy.transaction_modes_sql(isolation, read_only).try(&.presence)
      # A dialect that drops read_only (nil or a blank statement) would run the block read-write: refuse instead.
      raise DialectError.new(strategy.display_name, "Schema#transaction(read_only:)") if read_only && sql.nil?
      strategy.transaction_modes_before_begin? ? {sql, nil} : {nil, sql}
    end

    private def raise_nested_modes(isolation : IsolationLevel?, read_only : Bool) : NoReturn
      given = [("isolation:" if isolation), ("read_only:" if read_only)].compact
      raise ArgumentError.new(
        "#{given.join(" and ")} cannot change inside a transaction; set #{given.size > 1 ? "them" : "it"} on the outermost one")
    end

    # Creates a new migrator for the schema.
    # - **@return** [Migrator] the new migrator
    # **Example**
    # ```
    # migrator = schema.migrator
    # ```
    def migrator
      Migrator.new(self)
    end

    # Creates a new migrator with custom configuration for schema synchronization.
    # - **@param** config [MigratorConfig] the configuration for the migrator
    # - **@return** [Migrator] the new migrator with custom config
    # **Example**
    # ```
    # config = CQL::MigratorConfig.new(
    #   schema_file_path: "src/schemas/my_app_schema.cr",
    #   schema_name: :MyAppSchema,
    #   schema_symbol: :my_app_schema
    # )
    # migrator = schema.migrator(config)
    # ```
    def migrator(config : MigratorConfig)
      Migrator.new(self, config)
    end

    # Creates a schema dumper for this schema.
    # - **@return** [SchemaDump] the new schema dumper
    # **Example**
    # ```
    # dumper = schema.schema_dumper
    # ```
    def schema_dumper
      SchemaDump.from_schema(self)
    end

    # Declares a table in the schema; `Table#create!` or `Schema#build` creates it in the database.
    # - **@param** name [Symbol] the name of the table
    # - **@param** as [Symbol, String, nil] the alias of the table
    # - **@yield** the block runs with the table as its receiver
    # - **@return** [Table] the declared table
    # **Example**
    # ```
    # schema.table :tags do
    #   primary :id, Int64, auto_increment: true
    #   column :name, String
    # end
    # ```
    #
    def table(name : Symbol, as as_name : Symbol? = nil, comment : String? = nil, &)
      table = Table.new(name, self, as_name.try(&.to_s))
      table.table_comment = comment
      with table yield
      @tables[name] = table
      table
    end

    def table(name : Symbol, as as_name : String? = nil, comment : String? = nil, &)
      table = Table.new(name, self, as_name || "")
      table.table_comment = comment
      with table yield
      @tables[name] = table
      table
    end

    # Alter a table in the schema.
    # - **@param** table_name [Symbol] the name of the table
    # - **@yield** the block runs with an `AlterTable` as its receiver
    # **Example**
    # ```
    # schema.alter :users do
    #   add_column :phone, String
    # end
    # ```
    # **Example**
    # ```
    # schema.alter :users do
    #   remove_column :age
    # end
    # ```
    #
    # Where DDL is transactional, a rollback of the surrounding transaction also restores the table's declaration.
    # The restore puts back the whole declaration as it was before this `alter`, so it also undoes another fiber's
    # uncommitted `alter` of the same table.
    def alter(table_name : Symbol, &)
      alter_with(table_name) { |alter_table| with alter_table yield }
    end

    # :nodoc:
    # A proc that puts every table declaration back as it is now (tables added since are dropped from the schema),
    # for a migrator that runs the same migrations once per shard from the same starting declarations.
    def declarations_snapshot : ->
      tables = @tables.dup
      restores = tables.each_value.map(&.declaration_snapshot).to_a
      -> do
        restores.each(&.call)
        @tables.clear
        tables.each { |name, table| @tables[name] = table }
        nil
      end
    end

    # :nodoc:
    # `alter`, with the `AlterTable` handed to the block instead of being its receiver.
    def alter_with(table_name : Symbol, & : AlterTable ->)
      table = fetch_table(table_name)
      require_transactional_ddl!

      restore = table.declaration_snapshot
      alter_table = AlterTable.new(table, self)
      statements = begin
        yield alter_table
        outside = alter_table.outside_transaction?(dialect)
        require_no_transaction!("a concurrent index change") if outside
        alter_table.statements(new_generator)
      rescue ex
        # Nothing has run yet, so the declaration goes back on every dialect, also where DDL has no transaction.
        restore.call
        raise ex
      end

      registered = false
      begin
        run_ddl(statements, outside) { on_rollback(&restore); registered = true }
      rescue ex
        # No statement ran (the transaction never opened, or the first one outside a transaction failed), and no
        # rollback will put the declaration back.
        restore.call unless registered
        raise ex
      end
    end

    # :nodoc:
    # Runs *statements* in a DDL transaction, or one by one without any when *outside_transaction*
    # (an index built `CONCURRENTLY`). The block runs once: first, inside the transaction when there is one; else
    # after the first statement has run.
    def run_ddl(statements : Array(String), outside_transaction : Bool = false, &) : Nil
      if outside_transaction
        require_no_transaction!("a concurrent index change")
        # No transaction undoes these: the block is told once one has run, since from then on the change is partly there.
        with_connection do |connection|
          statements.each_with_index do |sql, position|
            connection.exec(sql)
            yield if position.zero?
          end
        end
      else
        ddl_transaction do
          yield
          with_connection { |connection| statements.each { |sql| connection.exec(sql) } }
        end
      end
    end

    # :nodoc:
    def run_ddl(statements : Array(String), outside_transaction : Bool = false) : Nil
      run_ddl(statements, outside_transaction) { }
    end

    # :nodoc:
    def require_no_transaction!(what : String) : Nil
      return unless active_transaction
      raise DialectError.new(dialect.display_name, "#{what} inside a transaction",
        "In a migration, add disable_ddl_transaction! to the class; elsewhere run it outside schema.transaction.")
    end

    # Runs schema changes atomically where DDL is transactional (a SAVEPOINT inside an open
    # transaction); where DDL commits implicitly, runs them bare and refuses inside an open transaction.
    def ddl_transaction(&)
      require_transactional_ddl!
      return yield unless dialect.supports_transactional_ddl?
      transaction { yield }
    end

    # Runs *hook* if the fiber's innermost open transaction on this schema rolls back, or, once that savepoint
    # committed, an enclosing one does; hooks run newest first. Dropped after the outermost commit and outside a
    # transaction, and not run when the block ended the transaction itself nor after a COMMIT whose outcome is unknown.
    # A COMMIT the block sends as SQL, or a statement that commits implicitly, is not seen: the hooks would still run.
    def on_rollback(&hook : ->) : Nil
      settled_frame.try { |frame| frame.rollback_hooks << hook }
    end

    # Runs *hook* once the fiber's outermost transaction on this schema commits, and at once when none is open;
    # hooks run in the order they were added. Dropped when that transaction, or the savepoint the hook was added in,
    # rolls back, after a COMMIT whose outcome is unknown, and inside a transaction this schema did not begin (a
    # lent `DB::Transaction`, `transaction(tx)`), whose commit it cannot see. A savepoint the block ended itself
    # (`tx.rollback`) cannot be told from one it committed (`tx.commit`): its hooks go on to the enclosing
    # transaction, so roll a savepoint back by raising. A raising hook is logged, not raised: the data is committed.
    #
    # ```
    # AppDB.transaction do
    #   user.save!
    #   AppDB.on_commit { Mailer.welcome(user) } # after COMMIT, not if the transaction rolls back
    # end
    # ```
    def on_commit(&hook : ->) : Nil
      if frame = settled_frame
        frame.rollback_hooks.on_commit(hook)
      else
        RollbackHooks.call_logged("after_commit callback", hook)
      end
    end

    # :nodoc:
    # Runs *hook* when the fiber's innermost open transaction on this schema rolls back (or an enclosing one, once
    # that savepoint committed), after the `on_rollback` undo steps; dropped outside a transaction.
    def on_rollback_callback(&hook : ->) : Nil
      settled_frame.try(&.rollback_hooks.on_rollback_callback(hook))
    end

    # Raises where DDL commits implicitly, because running it inside an open transaction would
    # silently commit the caller's pending work.
    private def require_transactional_ddl! : Nil
      return if active_transaction.nil? || dialect.supports_transactional_ddl?
      raise DialectError.new(dialect.display_name, "schema changes inside a transaction", "Run it outside the transaction.")
    end

    # The declared table *name*. Raises `CQL::UnknownTableError`, which names the declared tables and the
    # closest one, when there is none; `tables[name]?` answers nil instead. *model* is the model bound to
    # the table, for the message.
    def fetch_table(name : Symbol | String, model : String? = nil) : Table
      found = name.is_a?(Symbol) ? tables[name]? : tables.find { |declared, _| declared.to_s == name }.try(&.last)
      found || raise UnknownTableError.new(name.to_s, @name.to_s, tables.keys.map(&.to_s), model)
    end

    macro method_missing(call)
      def {{call.id}}
        fetch_table(:{{call.id}})
      end
    end
  end
end

require "./schema/transaction_retry"
