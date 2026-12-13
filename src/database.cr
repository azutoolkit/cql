require "./schema_dump"
require "./database_admin"

module CQL
  # What a live database holds, read from its catalog: `schema.database`. `schema.tables` is what the code
  # declares; this is what is there. Nothing is cached: every call reads the catalog again, through the
  # schema's own connection, so inside `schema.transaction` it sees that transaction's DDL.
  #
  # ```
  # db = AppDB.database
  # db.table?(:posts)         # => true
  # db.column?(:posts, :slug) # => false
  # db.indexes(:posts).map(&.name)
  # ```
  #
  # Names are matched exactly, as the database stores them, in the current database (PostgreSQL: the current
  # schema).
  struct Database
    alias Table = SchemaDump::TableInfo
    alias Column = SchemaDump::ColumnInfo
    alias Index = SchemaDump::IndexInfo
    alias ForeignKey = SchemaDump::ForeignKeyInfo
    alias UniqueConstraint = SchemaDump::UniqueInfo
    alias Check = SchemaDump::CheckInfo
    alias View = SchemaDump::ViewInfo
    alias EnumType = SchemaDump::EnumInfo

    # Raised by the readers of one table when the database has no table of that name.
    class TableNotFound < CQL::Error
      getter table : String

      def initialize(@table : String, known : Array(String))
        super("The database has no table #{@table.dump}; it has #{known.empty? ? "none" : known.sort.join(", ")}")
      end
    end

    # Raised by `view` when the database has no view of that name.
    class ViewNotFound < CQL::Error
      getter view : String

      def initialize(@view : String, known : Array(String))
        super("The database has no view #{@view.dump}; it has #{known.empty? ? "none" : known.join(", ")}")
      end
    end

    def initialize(@schema : Schema)
    end

    # Whether the database *url* names is there. Needs no schema: use it, `create` and `drop` before one is
    # built, since building a schema connects.
    def self.exists?(url : String, adapter : Adapter) : Bool
      admin(url, adapter).exists?
    end

    # Creates the database *url* names (SQLite: the file and its directory). False when it was already there.
    def self.create(url : String, adapter : Adapter) : Bool
      admin(url, adapter).create
    end

    # Drops the database *url* names (SQLite: deletes the file). False when there was none. *force* also ends
    # the sessions connected to it (PostgreSQL 13 and later). Raises `CQL::ProtectedEnvironmentError` in a
    # protected environment.
    def self.drop(url : String, adapter : Adapter, force : Bool = false) : Bool
      admin(url, adapter).drop(force)
    end

    protected def self.admin(url : String, adapter : Adapter) : DatabaseAdmin
      adapter.dialect.database_admin(URI.parse(adapter.driver_uri(url)))
    end

    # Whether the schema's database is there.
    def exists? : Bool
      Database.exists?(@schema.uri, @schema.adapter)
    end

    # Creates the schema's database. False when it was already there.
    def create : Bool
      Database.create(@schema.uri, @schema.adapter)
    end

    # Closes the schema's connections, then drops its database; the schema is of no use afterwards, also when
    # the drop itself fails. What can be refused (a protected environment, a schema without a URL, an
    # in-memory database) is refused before anything is closed. See `.drop`.
    def drop(force : Bool = false) : Bool
      DatabaseAdmin.guard!("Dropping the database")
      admin = Database.admin(@schema.uri, @schema.adapter)
      @schema.close
      admin.drop(force)
    end

    # The names of the database's tables, sorted.
    def tables : Array(String)
      inspector.table_names.sort!
    end

    def table?(name : String | Symbol) : Bool
      inspector.table_names.includes?(name.to_s)
    end

    # Everything about one table. Raises `TableNotFound`.
    def table(name : String | Symbol) : Table
      reader = inspector
      reader.table(name.to_s) || raise TableNotFound.new(name.to_s, reader.table_names)
    end

    # The database's views and materialized views, by name. `tables` lists neither.
    def views : Array(View)
      inspector.views.sort_by!(&.name)
    end

    def view?(name : String | Symbol) : Bool
      views.any? { |view| view.name == name.to_s }
    end

    # One view. Raises `ViewNotFound`.
    def view(name : String | Symbol) : View
      found = views
      found.find { |view| view.name == name.to_s } || raise ViewNotFound.new(name.to_s, found.map(&.name))
    end

    # The database's enum types, by name, each with its values in order; empty where it has no such types
    # (MySQL and SQLite: a MySQL `ENUM` belongs to its column, see `Column#values`).
    def enums : Array(EnumType)
      inspector.enums.sort_by!(&.name)
    end

    def enum?(name : String | Symbol) : Bool
      enums.any? { |type| type.name == name.to_s }
    end

    # The names of the enabled extensions, sorted; empty where the database has none (every one but
    # PostgreSQL).
    def extensions : Array(String)
      inspector.extensions.sort!
    end

    def extension?(name : String | Symbol) : Bool
      extensions.includes?(name.to_s)
    end

    # The names of the database's namespaces (`create_schema`), sorted, the system's own left out; empty on
    # MySQL, where a schema is a database, and on SQLite.
    def schemas : Array(String)
      inspector.namespaces.sort!
    end

    def schema?(name : String | Symbol) : Bool
      schemas.includes?(name.to_s)
    end

    def columns(table : String | Symbol) : Array(Column)
      self.table(table).columns
    end

    # False for a table the database does not have, too.
    def column?(table : String | Symbol, column : String | Symbol) : Bool
      !!inspector.table(table.to_s).try(&.column(column))
    end

    # The primary key's columns, in key order; empty for a table without one.
    def primary_key(table : String | Symbol) : Array(String)
      self.table(table).primary_key
    end

    def indexes(table : String | Symbol) : Array(Index)
      self.table(table).indexes
    end

    # Whether the table has an index on exactly *columns*, in that order. False for a missing table.
    # A partial index counts: read `Index#where` when the index must cover every row.
    def index?(table : String | Symbol, columns : Array, unique : Bool? = nil) : Bool
      wanted = columns.map(&.to_s)
      matching_index?(table, unique) { |index| index.columns == wanted }
    end

    # Whether the table has an index of that name.
    def index?(table : String | Symbol, *, name : String | Symbol, unique : Bool? = nil) : Bool
      matching_index?(table, unique) { |index| index.name == name.to_s }
    end

    def foreign_keys(table : String | Symbol) : Array(ForeignKey)
      self.table(table).foreign_keys
    end

    def unique_constraints(table : String | Symbol) : Array(UniqueConstraint)
      self.table(table).unique_constraints
    end

    def checks(table : String | Symbol) : Array(Check)
      self.table(table).checks
    end

    private def matching_index?(table : String | Symbol, unique : Bool?, & : Index -> Bool) : Bool
      return false unless found = inspector.table(table.to_s)
      found.indexes.any? { |index| (unique.nil? || index.unique? == unique) && yield index }
    end

    private def inspector : SchemaDump::Inspector
      reader = @schema.adapter.dialect.schema_inspector(SchemaDump::BoundReader.new(@schema))
      reader.lenient = true
      reader
    end
  end
end
