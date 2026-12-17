require "digest/crc32"

module CQL
  # :nodoc:
  # The lock that makes migrators of one records table take turns. `Migrator.new` and a run with migrations to apply
  # or roll back hold it. A wait longer than `MigratorConfig#lock_timeout` raises `Migrator::Error`.
  #
  # Where the dialect has a transaction lock (PostgreSQL, `Dialect#migration_lock_sql`) it is taken inside the DDL
  # transaction, which holds it until it ends. Where DDL commits on its own and the dialect has a session lock (MySQL,
  # `Dialect#session_lock_sql`) one connection takes it, keeps it while the block runs on the pool's other
  # connections, and gives it back. A dialect with neither (SQLite has one writer, CockroachDB no advisory locks)
  # takes none.
  struct MigrationLock
    # MySQL's limit on a lock name.
    LONGEST_NAME = 64
    # The wait without a `lock_timeout`: a year, which no run outlasts and every server takes as a number of seconds.
    UNBOUNDED_WAIT = 365 * 24 * 3600

    @@held = Set({UInt64, UInt64, Symbol}).new
    @@held_lock = CQL::Compat::Mutex.new

    private getter schema : Schema
    private getter config : MigratorConfig

    def initialize(@schema : Schema, @config : MigratorConfig)
    end

    private def dialect
      schema.dialect
    end

    # Runs the block as one schema change (`Schema#ddl_transaction`) while holding the lock.
    def hold(&) : Nil
      if config.session_lock? && dialect.session_lock_sql
        # `ddl_transaction` runs the block bare on such a dialect, after refusing a caller's open transaction.
        schema.ddl_transaction { hold_session { yield } }
      else
        schema.ddl_transaction { acquire; yield }
      end
    end

    # The name of the session lock. Such names are shared by every database of a server, so it holds the
    # *database* and the records table; a name over the limit keeps its start and ends in a checksum of the whole.
    def session_name(database : String?) : String
      table = config.migration_table_name.to_s.downcase.rpartition('.').last
      name = "cql_migrations:#{database}:#{table}"
      return name if name.size <= LONGEST_NAME
      suffix = ":#{Digest::CRC32.checksum(name).to_s(16)}"
      "#{name[0, LONGEST_NAME - suffix.size]}#{suffix}"
    end

    # `lock_timeout` as the whole seconds a session lock waits: rounded up, at least 1.
    def session_wait_seconds : Int32
      timeout = config.lock_timeout
      timeout ? timeout.total_seconds.clamp(1.0, UNBOUNDED_WAIT.to_f).ceil.to_i : UNBOUNDED_WAIT
    end

    private def hold_session(&) : Nil
      holder = {Fiber.current.object_id, schema.object_id, config.migration_table_name}
      # A migrator built while this fiber's run holds the lock would wait for itself on another connection.
      return yield unless @@held_lock.synchronize { @@held.add?(holder) }
      begin
        require_second_connection!
        schema.with_connection do |connection|
          name = take_session_lock(connection)
          begin
            yield
          ensure
            release_session_lock(connection, name)
          end
        end
      ensure
        @@held_lock.synchronize { @@held.delete(holder) }
      end
    end

    # Answers the name it locked. A connection that failed while asking may hold the lock, so it is closed:
    # that frees the lock on the server, where returning it to the pool would keep it.
    private def take_session_lock(connection : DB::Connection) : String
      name = session_name(dialect.current_database_sql.try { |sql| connection.query_one(sql, as: String?) })
      answer = connection.query_one(dialect.session_lock_sql.not_nil!, name, session_wait_seconds, as: Int64?)
      return name if answer == 1
      raise session_lock_refused(name, answer)
    rescue ex : Migrator::Error
      raise ex
    rescue error # whatever the driver raises: not every driver's errors are DB::Error
      connection.close
      raise error
    end

    private def session_lock_refused(name : String, answer : Int64?) : Migrator::Error
      unless answer == 0
        return Migrator::Error.new("The database could not take the migration lock #{name} " \
                                   "(#{dialect.display_name} answered #{answer.inspect}); nothing was run")
      end
      waited = config.lock_timeout ? session_wait_seconds.seconds : nil
      return lock_held_error(waited) if waited
      Migrator::Error.new("Another migrator holds the migration lock on #{config.migration_table_name}, and the " \
                          "database stopped waiting for it although MigratorConfig#lock_timeout sets no bound; " \
                          "nothing was run")
    end

    # An answer other than 1, or a release that fails (the connection is gone), means the lock may have ended
    # before the run did, so another migrator may have run meanwhile. The connection of a failed release is closed.
    private def release_session_lock(connection : DB::Connection, name : String) : Nil
      return unless sql = dialect.session_unlock_sql
      warn_lock_lost(name) unless connection.query_one(sql, name, as: Int64?) == 1
    rescue error
      connection.close
      warn_lock_lost(name, error)
    end

    private def warn_lock_lost(name : String, error : Exception? = nil) : Nil
      Migrator::Log.warn(exception: error) do
        "The migration lock #{name} could not be confirmed as held when the run ended: its connection may have " \
        "been interrupted, and another migrator may have run at the same time. Check the applied migrations"
      end
    end

    # The lock keeps one connection for the whole run, and the migrations need another.
    private def require_second_connection! : Nil
      return unless schema.source.pool_stats.max == 1
      raise Migrator::Error.new("Migrations on #{dialect.display_name} hold their lock on one connection and run on " \
                                "another: the pool allows only one (max_pool_size=1). Raise it to 2 or more, or run " \
                                "unlocked with MigratorConfig.new(session_lock: false)")
    end

    private def lock_held_error(timeout : Time::Span, cause : Exception? = nil) : Migrator::Error
      Migrator::Error.new("Another migrator holds the migration lock on #{config.migration_table_name}; gave up " \
                          "after #{timeout.total_seconds} s (MigratorConfig#lock_timeout) and ran nothing. " \
                          "Raise lock_timeout, or set it to nil to wait until that run ends", cause: cause)
    end

    # Keyed by the records table, so migrators of other tables do not wait.
    def acquire : Nil
      return unless sql = dialect.migration_lock_sql
      require_read_committed!
      schema.with_connection do |connection|
        within_lock_timeout(connection) { connection.exec(sql, key) }
      end
    end

    # Bounds the lock wait alone: the migrations then run under the lock_timeout the connection had.
    private def within_lock_timeout(connection : DB::Connection, &) : Nil
      timeout = config.lock_timeout
      read, set = dialect.lock_timeout_sql, dialect.set_lock_timeout_sql
      return yield unless timeout && read && set
      previous = connection.query_one(read, as: String)
      connection.exec(set, lock_timeout_milliseconds(timeout))
      begin
        yield
      rescue error
        raise error unless dialect.lock_timed_out?(error)
        raise lock_held_error(timeout, error)
      end
      connection.exec(set, previous)
    end

    # At least 1 ms (0 means no bound) and at most Int32::MAX ms, the largest lock_timeout PostgreSQL takes.
    private def lock_timeout_milliseconds(timeout : Time::Span) : String
      timeout.total_milliseconds.clamp(1.0, Int32::MAX.to_f).ceil.to_i.to_s
    end

    # A snapshot taken before the lock wait (REPEATABLE READ, SERIALIZABLE) misses the run it waited for.
    private def require_read_committed! : Nil
      return unless sql = dialect.transaction_isolation_sql
      level = schema.with_connection(&.query_one(sql, as: String))
      return if dialect.migration_lock_isolation_safe?(level)
      raise Migrator::Error.new("Migrations take an advisory lock and must run at READ COMMITTED, not " \
                                "#{level.upcase}: run them outside a REPEATABLE READ or SERIALIZABLE transaction and " \
                                "with default_transaction_isolation at READ COMMITTED")
    end

    # A CQL salt ("CQLM") in the high 32 bits keeps the key clear of the small integers apps use for their locks.
    private def key : Int64
      table = config.migration_table_name.to_s.downcase.rpartition('.').last
      (0x43514C4D_i64 << 32) | Digest::CRC32.checksum(table).to_i64
    end
  end
end
