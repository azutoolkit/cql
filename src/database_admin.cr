require "./exceptions"

module CQL
  # :nodoc:
  # Creates and drops one database: what `CQL::Database.create` and its siblings call. A dialect answers
  # `database_admin(uri)` with the one for its kind of database.
  abstract class DatabaseAdmin
    # The database the URL names.
    abstract def name : String
    abstract def exists? : Bool

    # False when the database was already there.
    abstract def create : Bool

    # False when there was no such database. *force* also ends the sessions connected to it. Raises
    # `CQL::ProtectedEnvironmentError` in a protected environment: no caller reaches `remove` around it.
    def drop(force : Bool = false) : Bool
      DatabaseAdmin.guard!("Dropping the database")
      remove(force)
    end

    protected abstract def remove(force : Bool) : Bool

    # Raises unless the environment (`CQL.config.env`, whatever its case) is unprotected or
    # `CQL_ALLOW_DESTRUCTIVE=1` is set.
    def self.guard!(task : String) : Nil
      environment = CQL.config.env
      return unless CQL.config.protected_environments.any? { |name| name.strip.downcase == environment.strip.downcase }
      return if ENV["CQL_ALLOW_DESTRUCTIVE"]? == "1"
      raise ProtectedEnvironmentError.new(task, environment)
    end

    # A database that is one file (SQLite): creating it is creating the file, dropping it deleting the file and
    # what SQLite keeps beside it.
    class SqliteFile < DatabaseAdmin
      SIDE_FILES = {"-wal", "-shm", "-journal"}
      HEADER     = "SQLite format 3\0"

      getter name : String

      def initialize(@name : String)
        # `sqlite3://%3Amemory%3A` reaches here as "[:memory:]": the URL parser reads the colons as an IPv6 host.
        if @name.empty? || @name.includes?(":memory:")
          raise ArgumentError.new("The database URL names no file (#{@name.inspect}): an in-memory database is neither created nor dropped")
        end
        raise ArgumentError.new("The database URL names a directory (#{@name})") if File.directory?(@name)
      end

      def exists? : Bool
        File.file?(name)
      end

      def create : Bool
        return false if exists?
        Dir.mkdir_p(File.dirname(name))
        File.touch(name)
        true
      end

      protected def remove(force : Bool) : Bool
        return false unless exists?
        require_database_file!
        return false unless File.delete?(name)
        SIDE_FILES.each { |suffix| File.delete?(name + suffix) }
        true
      end

      # A URL pointing at some other file by mistake must not delete it: an empty file or a SQLite database only.
      private def require_database_file! : Nil
        return if File.size(name).zero?
        header = File.open(name, &.read_string(HEADER.bytesize)) rescue ""
        raise CQL::Error.new("#{name} is not a SQLite database: not deleted") unless header == HEADER
      end
    end

    # A database on a server: asked for and changed over one short connection to the dialect's maintenance
    # database, since a session cannot create or drop the database it is in.
    class Server < DatabaseAdmin
      getter name : String

      def initialize(@dialect : Expression::BaseDialect, @uri : URI)
        @name = @dialect.database_name(@uri)
        raise ArgumentError.new("The database URL names no database") if @name.empty?
        raise ArgumentError.new("Invalid database name #{@name.inspect}") if @name.each_char.any?(&.control?)
      end

      def exists? : Bool
        connected { |db| exists?(db) }
      end

      def create : Bool
        statement = @dialect.create_database_sql(name)
        connected do |db|
          next false if exists?(db)
          begin
            db.exec(statement)
            true
          rescue error
            # Another process created it between the question and the statement: it is there, as asked.
            raise error unless exists?(db)
            false
          end
        end
      end

      protected def remove(force : Bool) : Bool
        statement = @dialect.drop_database_sql(name, force)
        connected do |db|
          next false unless exists?(db)
          db.exec(statement) # IF EXISTS: another process may drop it first
          true
        end
      end

      # The URL of the connection the work runs over: the same server, user and options, the maintenance
      # database, a pool of one. The other query pairs are kept as written: parsing and writing them again
      # would turn `%20` into `+`, which the PostgreSQL driver reads as a plus.
      def maintenance_uri : URI
        uri = @uri.dup
        uri.path = "/#{@dialect.maintenance_database}"
        kept = @uri.query.to_s.split('&', remove_empty: true).reject do |pair|
          POOL_OPTIONS.includes?(URI.decode_www_form(pair.partition('=').first))
        end
        uri.query = (kept + POOL_OPTIONS.map { |option| "#{option}=1" }).join('&')
        uri
      end

      private POOL_OPTIONS = %w[initial_pool_size max_pool_size]

      private def exists?(db : DB::Database) : Bool
        db.query_one(@dialect.database_exists_query, name, as: Int64) > 0
      end

      private def connected(& : DB::Database -> Bool) : Bool
        db = DB.open(maintenance_uri)
        begin
          yield db
        ensure
          db.close rescue nil # a failed close must not hide what the block raised
        end
      end
    end
  end
end
