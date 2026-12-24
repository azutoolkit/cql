require "db"
require "json"
require "./exceptions"
require "./atomic_file"
require "./cql"

module CQL
  # The `SchemaDump` class provides functionality to reverse-engineer a database schema
  # and generate a CQL schema definition file by inspecting existing database tables,
  # columns, indexes, and foreign keys.
  #
  # **Example** Dumping a SQLite database schema
  # ```
  # dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, "sqlite3://db/myapp.db")
  # dumper.dump_to_file("src/schemas/myapp_schema.cr", :MyApp, :myapp)
  # ```
  #
  # **Example** Dumping a PostgreSQL database schema
  # ```
  # dumper = CQL::SchemaDump.new(CQL::Adapter::Postgres, "postgresql://user:pass@localhost/mydb")
  # dumper.dump_to_file("src/schemas/production_schema.cr", :ProductionDB, :production_db)
  # ```
  class SchemaDump
    Log = CQL::ConfiguredLog

    class Error < CQL::Error; end

    DEFAULT_SCHEMA_DUMP_FILE_PATH = "./src/schemas/schema.cr"

    FOREIGN_KEY_RULES = {"cascade", "restrict", "set_null", "set_default", "no_action"}
    # Letters of any script, digits and underscores: what the databases accept unquoted and Crystal as a bare symbol.
    NAME_PATTERN = /\A[\p{L}_][\p{L}\p{N}_]*\z/
    # Hangul fillers are letters that render as nothing, so `a\u3164` would read as `a` in the schema file.
    INVISIBLE_LETTERS = {'\u115F', '\u1160', '\u3164', '\uFFA0'}
    # Unquoted, these build a different table without an error: SQLite reads `constraint TEXT` as a table
    # constraint, PostgreSQL reads `like VARCHAR` as a LIKE clause. Other keywords build or fail loudly. Both are
    # refused on every dialect, simpler than a per-dialect list.
    MISREAD_NAMES = {"constraint", "like"}

    # Query parameters the committed fallback URI keeps (compared case-insensitively): the connection, pool and
    # pragma settings CQL and its drivers read, none of them a secret. Any other parameter may hold one.
    FALLBACK_URI_PARAMS = Set{
      "sslmode", "sslrootcert", "sslca", "application_name", "connect_timeout", "host", "port", "encoding",
      "auth_methods", "statement_cache_size", "prepared_statements", "prepared_statements_cache", "pool_size",
      "pool_min_size", "max_pool_size", "initial_pool_size", "max_idle_pool_size", "checkout_timeout",
      "retry_attempts", "retry_delay", "query_timeout", "health_check_after", "max_queries", "max_idle_lifetime",
      "journal_mode", "synchronous", "foreign_keys", "busy_timeout", "cache_size", "wal_autocheckpoint",
      "min_protocol_version", "max_protocol_version", "binary_params",
    }

    getter adapter : Adapter
    getter uri : String
    private getter db : Reader

    # :nodoc:
    # Introspection follows the schema's resource instead of reopening its URI.
    class BoundReader
      def initialize(@schema : Schema)
      end

      def query_all(*args, **options)
        @schema.with_connection(&.query_all(*args, **options))
      end

      def query_each(*args, **options, &)
        @schema.with_connection { |connection| connection.query_each(*args, **options) { |rows| yield rows } }
      end

      def close : Nil
      end
    end

    # :nodoc:
    # What an `Inspector` queries: a database of the dump's own, or the schema's connections.
    alias Reader = DB::Database | BoundReader

    def initialize(schema : Schema)
      @adapter = schema.adapter
      @uri = schema.uri? || ""
      @db = BoundReader.new(schema)
    end

    # Initialize the schema dumper
    # - **@param** adapter [Adapter] The database adapter to use
    # - **@param** uri [String] The database connection URI
    # - **@raise** [Error] If connection fails
    def initialize(@adapter : Adapter, @uri : String)
      @db = open_database_connection(@uri)
    end

    # Dump the database schema to a file
    # - **@param** file_path [String] Path where to save the schema file
    # - **@param** schema_name [Symbol] Name for the schema constant
    # - **@param** schema_symbol [Symbol] Symbol name for the schema
    # - **@param** env_var [String] The environment variable the file's `uri:` line reads
    # - **@param** header [String?] The file's opening, in place of the `CQL::Schema.define(...) do` lines (see
    #   `#generate_schema_content`)
    def dump_to_file(file_path : String = DEFAULT_SCHEMA_DUMP_FILE_PATH, schema_name : Symbol = :AppSchema,
                     schema_symbol : Symbol = :app_schema, env_var : String = "DATABASE_URL", header : String? = nil)
      schema_content = generate_schema_content(schema_name, schema_symbol, env_var, header: header)

      AtomicFile.replace(file_path) { |file| file << schema_content }
      Log.info { "Schema dumped to #{file_path}" }
    end

    # Create a SchemaDump instance from an existing CQL::Schema
    # This is useful for migration integration where you already have a schema instance
    # - **@param** schema [CQL::Schema] The existing schema instance
    # - **@return** [SchemaDump] New SchemaDump instance
    def self.from_schema(schema : CQL::Schema)
      new(schema)
    end

    # Yields a dumper for *schema*'s database and closes its connections afterwards.
    # - **@return** the block's value
    def self.open(schema : CQL::Schema, &)
      dumper = from_schema(schema)
      begin
        yield dumper
      ensure
        dumper.close
      end
    end

    # Generate the schema content as a string
    # - **@param** schema_name [Symbol] Name for the schema constant
    # - **@param** schema_symbol [Symbol] Symbol name for the schema
    # - **@param** env_var [String] The environment variable the `uri:` line reads
    # - **@param** header [String?] What opens the file in place of the `CQL::Schema.define(...) do` lines, for a
    #   schema declared another way (`AppDB = Azu::CQL.schema :app_db do`), with any comments above it. It must open a
    #   block: the tables follow it and `end` closes it. Trusted text, written as given.
    # - **@return** [String] The generated schema content
    def generate_schema_content(schema_name : Symbol, schema_symbol : Symbol, env_var : String = "DATABASE_URL",
                                header : String? = nil) : String
      inspector = @adapter.dialect.schema_inspector(@db)
      tables = inspector.tables
      tables.each { |table| check_names(table) }
      views = noted(inspector, "views", &.views)
      enums = noted(inspector, "enum types", &.enums)
      extensions = noted(inspector, "extensions", &.extensions)

      String.build do |str|
        if header
          raise ArgumentError.new("The schema file header is empty: leave it nil for CQL::Schema.define") if header.blank?
          str << header.chomp << '\n'
        else
          str << "#{schema_name} = CQL::Schema.define(\n"
          str << "  :#{schema_symbol},\n"
          str << "  adapter: CQL::Adapter::#{@adapter},\n"
          str << "  uri: #{uri_expression(env_var)}) do\n"
        end

        body = String.build do |parts|
          tables.each { |table| parts << generate_table_definition(table) }
          extensions.each { |name| parts << extension_note(name) }
          enums.each { |enum_type| parts << enum_note(enum_type) }
          views.each { |view| parts << view_note(view) }
        end
        # Each table block ends with a blank line; the last one is dropped, as `crystal tool format` writes it.
        str << body.rstrip('\n') << '\n' unless body.empty?
        str << "end\n"
      end
    end

    # The notes are a courtesy: a catalog that will not list its views or types does not stop the dump of
    # the tables.
    private def noted(inspector : Inspector, what : String, & : Inspector -> Array(T)) : Array(T) forall T
      yield inspector
    rescue error
      Log.warn { "Schema dump: the #{what} could not be read, so the file does not name them (#{error.message})" }
      [] of T
    end

    # `plpgsql` comes with every PostgreSQL database.
    private def extension_note(name : String) : String
      return "" if name == "plpgsql"
      "  # The extension #{name.dump} is not enabled here: a schema file declares tables. " \
      "A migration enables it (enable_extension).\n"
    end

    private def enum_note(enum_type : EnumInfo) : String
      "  # The enum type #{enum_type.name.dump} (#{enum_type.values.join(", ", &.dump)}) is not declared here: a schema file " \
      "declares tables. A migration creates it (create_enum) before a table that uses it.\n"
    end

    # A schema file declares tables: a view is named, so that its absence from the file is not read as its
    # absence from the database.
    private def view_note(view : ViewInfo) : String
      kind, verb = view.materialized? ? {"materialized view", "create_materialized_view"} : {"view", "create_view"}
      "  # The #{kind} #{view.name.dump} is not declared here: a schema file declares tables. " \
      "A migration creates it (#{verb}), and structure_dump carries its definition.\n"
    end

    # The file gets committed, so it reads *env_var* and falls back to the URI without credentials, fragment or
    # unknown query parameters; a URI that does not parse gets no fallback, as its password cannot be told apart.
    private def uri_expression(env_var : String) : String
      if fallback = credential_free_uri(@uri)
        %(ENV.fetch(#{env_var.inspect}, #{fallback.inspect}))
      else
        %(ENV[#{env_var.inspect}])
      end
    end

    private def credential_free_uri(uri : String) : String?
      parsed = URI.parse(uri)
      parsed.password = nil
      parsed.fragment = nil
      parsed.query = parsed.query.try { |query| allowlisted_query(query) }
      parsed.to_s
    rescue URI::Error
      nil
    end

    # Keeps each kept pair as written: re-encoding would turn `%20` into `+`, which CQL's driver reads literally.
    # Splits on `;` too, as Crystal's query parsers do, so `a=1;password=x` is two pairs, not one kept one.
    private def allowlisted_query(query : String) : String?
      query.split(/[&;]/).select { |pair| fallback_param?(URI.decode(pair.partition('=').first)) }.join('&').presence
    end

    # ASCII-only folding: `downcase` would fold the Kelvin sign in `health_chec\u212A_after` to an allowlisted key.
    private def fallback_param?(key : String) : Bool
      FALLBACK_URI_PARAMS.includes?(key.downcase(Unicode::CaseOptions::ASCII))
    end

    # Map Crystal type to the correct CQL column method
    private def get_column_method(crystal_type : String) : String
      case crystal_type
      when "Int32"        then "integer"
      when "Int64"        then "bigint"
      when "UInt32"       then "integer" # No specific UInt32 method, use integer
      when "UInt64"       then "bigint"  # No specific UInt64 method, use bigint
      when "Float32"      then "float"
      when "Float64"      then "double"
      when "String"       then "text" # Use text for general strings
      when "Bool"         then "boolean"
      when "Time"         then "timestamp"
      when "Date"         then "date"
      when "Time::Span"   then "interval"
      when "Slice(UInt8)" then "blob"
      when "JSON::Any"    then "json"
      when "BigDecimal"   then "decimal"
      else                     "text" # Default fallback
      end
    end

    # The options a column carries beyond its type: a length and a collation on text, a precision on a timestamp, a comment.
    private def column_options(table : TableInfo, column : ColumnInfo) : String
      String.build do |str|
        column.size.try { |length| str << ", size: " << length }
        column.precision.try { |digits| str << ", precision: " << digits } if column.type.in?("Time", "BigDecimal") || column.time_of_day?
        column.scale.try { |digits| str << ", scale: " << digits } if column.type == "BigDecimal"
        str << ", array: true" if column.array?
        str << ", collation: " << column.collation.inspect if writable_collation?(table, column)
        column.comment.try { |text| str << ", comment: " << text.inspect }
        column.generated.try { |expression| str << ", generated: " << expression.dump << (column.stored? ? "" : ", stored: false") }
      end
    end

    # A collation is written on a text column when CQL's DDL can name it; a name it would refuse leaves a note.
    private def writable_collation?(table : TableInfo, column : ColumnInfo) : Bool
      name = column.collation
      return false unless name && column.type == "String"
      if column.values || column.enum_type
        table.notes << "enum column #{column.name.dump} is written without its collation (#{name.dump}): enum_column takes none"
        return false
      end
      return true if name.matches?(BaseColumn::COLLATION_NAME)
      table.notes << "column #{column.name.dump} is written without its collation (#{name.dump}): CQL's DDL could not write that name"
      false
    end

    # A default CQL's DDL could not build the column with is left out, with a note.
    private def writable_default(table : TableInfo, column : ColumnInfo) : String?
      default = column.default
      return default if default.nil? || !column.sql_type.try(&.text?) || @adapter.dialect.text_default?
      table.notes << "the default of the text column #{column.name.dump} is not kept (#{default.dump})"
      nil
    end

    # `primary` takes neither a length, a comment nor a collation: a key that has one says so in a note.
    private def note_key_options(table : TableInfo, key : ColumnInfo) : Nil
      key.size.try { |length| table.notes << "the length of the primary key #{key.name.dump} is not kept (#{length})" }
      key.comment.try { |text| table.notes << "the comment of the primary key #{key.name.dump} is not kept (#{text.dump})" }
      key.collation.try { |name| table.notes << "the collation of the primary key #{key.name.dump} is not kept (#{name.dump})" }
    end

    # Generate table definition code
    private def generate_table_definition(table : TableInfo) : String
      String.build do |str|
        str << "  table #{symbol(table.name)} do\n"
        table.comment.try { |text| str << "    table_comment " << text.inspect << '\n' }

        primary_columns = table.columns.select(&.primary_key?)
        single_key = primary_columns.size == 1 ? primary_columns.first : nil
        if pk = single_key
          str << "    primary #{symbol(pk.name)}, #{pk.type}"
          str << ", auto_increment: false" unless pk.auto_increment?
          str << ", sql_type: :#{pk.sql_type.to_s.downcase}" if pk.sql_type
          str << "\n"
          note_key_options(table, pk)
        end

        has_created_at = table.columns.any? { |column| column.name == "created_at" }
        has_updated_at = table.columns.any? { |column| column.name == "updated_at" }
        timestamp_columns = table.columns.select { |column| {"created_at", "updated_at"}.includes?(column.name) }
        use_timestamps_macro = has_created_at && has_updated_at && timestamp_columns.all? { |column| column.type == "Time" && column.sql_type.nil? && column.comment.nil? } &&
                               timestamp_columns.map { |column| {column.default, column.precision} }.uniq!.size == 1

        table.columns.reject { |column| column.name == single_key.try(&.name) }.each do |column|
          if use_timestamps_macro && (column.name == "created_at" || column.name == "updated_at")
            next
          end

          if column.type == "UUID"
            str << "    column #{symbol(column.name)}, UUID"
          elsif values = column.values
            str << "    enum_column #{symbol(column.name)}, values: #{values.inspect}"
          elsif (enum_type = column.enum_type) && enum_type.split('.').all? { |part| Identifier.valid?(part) }
            str << "    enum_column #{symbol(column.name)}, type: #{enum_type.includes?('.') ? enum_type.dump : symbol(enum_type)}"
          elsif column.time_of_day?
            str << "    time #{symbol(column.name)}"
          else
            str << "    #{get_column_method(column.type)} #{symbol(column.name)}"
          end
          str << ", sql_type: :#{column.sql_type.to_s.downcase}" if column.sql_type
          # SQLite lets the columns of a primary key be null; the table DSL declares them required.
          str << ", null: true" if column.nullable? && !(table.primary_key.size > 1 && column.primary_key?)
          writable_default(table, column).try { |default| str << ", default: " << default.inspect }
          str << ", unique: true" if column.unique?
          str << column_options(table, column)
          str << "\n"
        end

        if use_timestamps_macro
          str << "    timestamps"
          timestamp_columns.first.precision.try { |digits| str << " precision: " << digits }
          str << "\n"
        end
        str << constraint_lines(table, composite_key: table.primary_key.size > 1 ? table.primary_key : nil)

        table.foreign_keys.each do |foreign_key|
          str << "    foreign_key [#{symbols(foreign_key.columns)}], "
          str << "references: #{symbol(foreign_key.references_table)}, "
          str << "references_columns: [#{symbols(foreign_key.references_columns)}]"
          str << rule_option("on_delete", foreign_key.on_delete)
          str << rule_option("on_update", foreign_key.on_update)
          foreign_key.deferrable.try { |mode| str << ", deferrable: :" << mode }
          str << "\n"
        end

        str << "  end\n\n"
      end
    end

    # The lines after the columns: unique constraints, checks, indexes, then what the table DSL cannot say yet,
    # as comments, so nothing the database holds is dropped in silence.
    private def constraint_lines(table : TableInfo, composite_key : Array(String)?) : String
      notes = table.notes.dup
      declared = table.columns.map(&.name).to_set
      String.build do |str|
        if composite_key && !undeclared_column?(composite_key, declared, "the primary key", notes)
          str << "    primary_key [#{symbols(composite_key)}]\n"
        end
        table.unique_constraints.each do |unique|
          next if undeclared_column?(unique.columns, declared, "unique constraint on", notes)
          str << "    unique [#{symbols(unique.columns)}]#{name_option(unique.name, "unique constraint", notes)}\n"
        end
        table.checks.each do |check|
          str << "    check #{check.condition.inspect}#{name_option(check.name, "check constraint", notes)}\n"
        end
        table.indexes.each do |index|
          next if undeclared_column?(index.columns - index.expressions, declared, "index #{index.name.dump} on", notes)
          next if unnamed_expression?(index, notes)
          name = index.name == "idx_#{table.name}_#{index.columns.join("_")}" && !index.expression? ? nil : index.name
          keys = index.columns.join(", ") { |key| index.expressions.includes?(key) ? key.inspect : symbol(key) }
          str << "    index [#{keys}]#{", unique: true" if index.unique?}#{name_option(name, "index", notes)}"
          index.where.try { |condition| str << ", where: " << condition.inspect }
          str << '\n'
        end
        notes.each do |note|
          Log.warn { "Schema dump of #{table.name}: #{note}" }
          str << "    # #{note}\n"
        end
      end
    end

    # A column the dump does not write (SQLite does not list a generated column) cannot be named in a line of
    # the dump either: its name was never checked, and the table block would not declare it.
    private def undeclared_column?(columns : Array(String), declared : Set(String), what : String, notes : Array(String)) : Bool
      return false unless missing = columns.find { |column| !declared.includes?(column) }
      notes << "#{what} (#{columns.join(", ").dump}) is not dumped: the dump does not write column #{missing.dump}"
      true
    end

    # An index on an expression cannot do without its name, so one whose name the DDL could not write is left out.
    private def unnamed_expression?(index : IndexInfo, notes : Array(String)) : Bool
      return false if !index.expression? || writable_name?(index.name)
      notes << "index #{index.name.dump} is not dumped: it indexes an expression and CQL's DDL could not write its name"
      true
    end

    # `, name: "..."` for a name the DDL can write unquoted; any other name is left out, with a note.
    private def name_option(name : String?, kind : String, notes : Array(String)) : String
      return "" unless name
      return ", name: #{name.inspect}" if writable_name?(name)
      notes << "the name #{name.dump} of #{kind == "index" ? "an" : "a"} #{kind} is not kept: CQL's DDL could not write it"
      ""
    end

    # The DDL validates these names with CQL::Identifier and writes them unquoted, so the database folds them.
    private def writable_name?(name : String) : Bool
      name.valid_encoding? && CQL::Identifier.valid?(name) && name.size <= CQL::Index::MAX_NAME_LENGTH &&
        @adapter.dialect.fold_unquoted_name(name) == name
    end

    # The dumped schema does not set `quote_identifiers`, so its DDL writes names unquoted: a schema built from a
    # dump holding any other name would run the SQL in it.
    private def check_names(table : TableInfo) : Nil
      check_name(table.name, "name", table.name)
      table.columns.each { |column| check_name(table.name, "column", column.name) }
      table.foreign_keys.each do |key|
        key.columns.each { |name| check_foreign_key_name(table.name, "foreign key column", name) }
        check_foreign_key_name(table.name, "referenced table", key.references_table)
        key.references_columns.each { |name| check_foreign_key_name(table.name, "referenced column", name) }
        {key.on_delete, key.on_update}.each { |rule| check_rule(table.name, rule) }
      end
    end

    private def check_name(table : String, kind : String, name : String) : Nil
      unless plain_name?(name)
        refuse_name(table, kind, name, "is not a plain identifier; CQL's DDL does not quote names, so building a " \
                                       "schema from it would run SQL in the name")
      end
      folded = @adapter.dialect.fold_unquoted_name(name)
      if MISREAD_NAMES.includes?(folded.downcase)
        refuse_name(table, kind, name, "is a keyword CQL's unquoted DDL reads as SQL, so the schema would build differently")
      end
      unless folded == name
        refuse_name(table, kind, name, "is folded to #{folded.dump} by the database in CQL's unquoted DDL, so it would " \
                                       "name another table or column")
      end
    end

    private def refuse_name(table : String, kind : String, name : String, reason : String) : NoReturn
      raise Error.new("Cannot dump table #{table.dump}: #{kind} #{name.dump} #{reason}. Rename it first")
    end

    # Valid UTF-8 in NFC (a decomposed name reads as its composed form), letters, digits and underscores, no filler.
    private def plain_name?(name : String) : Bool
      name.valid_encoding? && NAME_PATTERN.matches?(name) && name.unicode_normalized?(:nfc) &&
        name.each_char.none?(&.in?(INVISIBLE_LETTERS))
    end

    # The foreign key DDL validates its names with CQL::Identifier, which takes ASCII letters, digits and underscores only.
    private def check_foreign_key_name(table : String, kind : String, name : String) : Nil
      return if name.valid_encoding? && CQL::Identifier.valid?(name)
      raise Error.new("Cannot dump table #{table.dump}: #{kind} #{name.dump} is not an ASCII identifier, which " \
                      "CQL's foreign key DDL requires, so the dumped schema would not build. Rename it first")
    end

    private def check_rule(table : String, rule : String) : Nil
      return if FOREIGN_KEY_RULES.includes?(rule)
      raise Error.new("Cannot dump table #{table.inspect}: foreign key rule #{rule.inspect} is not one of #{FOREIGN_KEY_RULES.join(", ")}")
    end

    # A rule `check_names` accepted, left out for CQL's default no_action.
    private def rule_option(option : String, rule : String) : String
      rule == "no_action" ? "" : ", #{option}: :#{rule}"
    end

    # Only a `NAME_PATTERN` name gets here (`check_names`), which Crystal reads as a bare symbol.
    private def symbol(name : String) : String
      ":#{name}"
    end

    private def symbols(names : Array(String)) : String
      names.join(", ") { |name| symbol(name) }
    end

    # Close the database connection
    def close
      @db.close
    end

    # Helper method to open database connection with proper error handling
    private def open_database_connection(uri : String) : DB::Database
      DB.open(@adapter.driver_uri(uri))
    rescue ex : Exception
      raise Error.new("Failed to connect to database: #{ex.message}")
    end

    # A view as the database reports it. `CQL::Database::View` is this type. The definition is the view's
    # query as the database keeps it, which PostgreSQL and MySQL rewrite.
    record ViewInfo, name : String, definition : String, materialized : Bool = false do
      def materialized? : Bool
        materialized
      end
    end

    # An enum type as the database reports it, its values in the type's order. `CQL::Database::EnumType` is
    # this type.
    record EnumInfo, name : String, values : Array(String)

    # A table as the database reports it. `CQL::Database::Table` is this type.
    struct TableInfo
      property name : String
      property columns : Array(ColumnInfo) = [] of ColumnInfo
      property foreign_keys : Array(ForeignKeyInfo) = [] of ForeignKeyInfo
      # The indexes that are not a constraint's, on plain ascending columns. Others are in `notes`.
      property indexes : Array(IndexInfo) = [] of IndexInfo
      # UNIQUE constraints over several columns; one over a single column is that column's `unique?`.
      property unique_constraints : Array(UniqueInfo) = [] of UniqueInfo
      property checks : Array(CheckInfo) = [] of CheckInfo
      # The primary key's columns, in key order.
      property primary_key : Array(String) = [] of String
      # The table's comment, nil when it has none (SQLite keeps none).
      property comment : String? = nil
      # What the table holds that CQL's table DSL cannot express (a partial index, say), one sentence each.
      property notes : Array(String) = [] of String

      def initialize(@name : String)
      end

      # The column named *name*, nil when the table has none.
      def column(name : String | Symbol) : ColumnInfo?
        columns.find { |column| column.name == name.to_s }
      end
    end

    # An index that is not a constraint's, ascending. `CQL::Database::Index` is this type.
    # `columns` holds its keys in order: column names, and for a key that is an expression its text as the
    # database reports it, listed again in `expressions`. `where` is the condition of a partial index.
    record IndexInfo, name : String, columns : Array(String), unique : Bool, where : String? = nil,
      expressions : Array(String) = [] of String do
      def unique? : Bool
        unique
      end

      def partial? : Bool
        !where.nil?
      end

      def expression? : Bool
        !expressions.empty?
      end
    end

    # A UNIQUE constraint over several columns. `CQL::Database::UniqueConstraint` is this type.
    record UniqueInfo, columns : Array(String), name : String? = nil

    # A CHECK constraint, its condition as the database stores it. `CQL::Database::Check` is this type.
    record CheckInfo, condition : String, name : String? = nil

    # A column as the database reports it. `CQL::Database::Column` is this type.
    struct ColumnInfo
      property name : String
      # The name of the Crystal type CQL reads the column as (`"Int64"`, `"String"`); `"String"` for a type it
      # does not know.
      property type : String
      property? nullable : Bool
      # The default as the database reports it, as text.
      property default : String?
      property? primary_key : Bool
      # Under a one-column UNIQUE constraint.
      property? unique : Bool
      property sql_type : SQLType?
      property? auto_increment : Bool
      # The collation the column names, nil when it takes the database's or the table's own.
      property collation : String?
      # The column's comment, nil when it has none (SQLite keeps none).
      property comment : String?
      # The fractional seconds digits of a timestamp when they are not what CQL declares by default
      # (6 on PostgreSQL and CockroachDB, 3 on MySQL); SQLite keeps none.
      property precision : Int32?
      # The digits a decimal column (`type` is `"BigDecimal"`) keeps after the point; its `precision` is
      # the digits it keeps in all. Both are nil for a decimal declared without them.
      property scale : Int32?
      # The declared length of a MySQL `VARCHAR` when it is not the 255 CQL declares by default, nil for any
      # other column.
      property size : Int32?
      # An array of `type` (PostgreSQL and CockroachDB).
      property? array : Bool
      # A time of day without a date (`TIME`). Its `type` is `"Time::Span"` on PostgreSQL and CockroachDB (the
      # time since midnight) and `"String"` on SQLite. MySQL's `TIME` is also what CQL declares an interval
      # as there, so it reads as an interval and this is false.
      property? time_of_day : Bool
      # The values of a MySQL `ENUM` column, nil for any other column. Elsewhere an enum column is a string
      # column and a check constraint, which is in the table's `checks`.
      property values : Array(String)?
      # The enum type the column is of (PostgreSQL, CockroachDB), nil for any other column. Its `type` is
      # `"String"`.
      property enum_type : String?
      # The expression a generated column is computed from, as the database keeps it; nil for a column that
      # is written.
      property generated : String?
      # A generated column keeps its value in the row, or computes it when read (`stored?` is false).
      property? stored : Bool

      def initialize(@name : String, @type : String, @nullable : Bool = false, @default : String? = nil,
                     @primary_key : Bool = false, @unique : Bool = false, @sql_type : SQLType? = nil, @auto_increment : Bool = true,
                     @collation : String? = nil, @comment : String? = nil, @precision : Int32? = nil, @scale : Int32? = nil,
                     @array : Bool = false, @time_of_day : Bool = false, @values : Array(String)? = nil,
                     @enum_type : String? = nil, @generated : String? = nil, @stored : Bool = true,
                     @size : Int32? = nil)
      end

      def null? : Bool
        nullable?
      end

      def primary? : Bool
        primary_key?
      end
    end

    # A foreign key; its rules are CQL's names (`"cascade"`, `"no_action"`). `CQL::Database::ForeignKey` is
    # this type.
    struct ForeignKeyInfo
      property columns : Array(String)
      property references_table : String
      property references_columns : Array(String)
      property on_delete : String
      property on_update : String

      # The constraint's name; nil on SQLite, which does not report it.
      property name : String?

      # `"immediate"` or `"deferred"` for a deferrable key, nil for one checked at each statement.
      # Read on PostgreSQL only.
      property deferrable : String?

      def initialize(@columns : Array(String), @references_table : String, @references_columns : Array(String), @on_delete : String = "no_action", @on_update : String = "no_action",
                     @name : String? = nil, @deferrable : String? = nil)
      end
    end
  end
end

require "./schema_dump/*"
