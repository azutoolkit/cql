require "./inspector"
require "./sqlite_table_sql"

module CQL
  class SchemaDump
    # :nodoc:
    # Reads a SQLite database through its pragmas. Each query finishes before the next starts, so one
    # connection is enough.
    class SqliteInspector < Inspector
      def table_names : Array(String)
        @db.query_all("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'", as: String)
      end

      def views : Array(ViewInfo)
        rows = @db.query_all("SELECT name, sql FROM sqlite_master WHERE type = 'view' ORDER BY name", as: {String, String})
        rows.map { |(name, sql)| ViewInfo.new(name, self.class.view_query(sql)) }
      end

      VIEW_NAME = /(?:"(?:[^"]|"")*"|`(?:[^`]|``)*`|\[[^\]]*\]|'(?:[^']|'')*'|[^\s(."`\['.]+)/

      VIEW_STATEMENT = /\A\s*CREATE\s+(?:TEMP(?:ORARY)?\s+)?VIEW\s+(?:IF\s+NOT\s+EXISTS\s+)?(?:#{VIEW_NAME}\s*\.\s*)?#{VIEW_NAME}\s*(?:\([^)]*\)\s*)?AS\b\s*(.*)\z/im

      # The query of a `CREATE VIEW` statement as SQLite keeps it: what follows the `AS` after the view's
      # name and column list. A statement it cannot read is returned whole.
      def self.view_query(sql : String) : String
        sql.match(VIEW_STATEMENT).try(&.[1].strip) || sql
      end

      def read_table(table_name : String) : TableInfo
        table_info = TableInfo.new(table_name)
        table_sql = SqliteTableSql.new(@db.query_all("SELECT sql FROM sqlite_master WHERE type='table' AND name = ?", table_name, as: String).first)
        unique_columns = sqlite_unique_columns(table_name)
        integer_columns = [] of String

        # Get columns
        # `table_xinfo` lists the generated columns too (hidden 2 and 3), which `table_info` leaves out.
        @db.query_each(%(SELECT name, type, "notnull", dflt_value, pk, hidden FROM pragma_table_xinfo(?) WHERE hidden IN (0, 2, 3)), table_name) do |col_rs|
          column_name = col_rs.read(String)
          # SQLite reads the words into a generated column's type: `INTEGER GENERATED ALWAYS`.
          column_type = col_rs.read(String).sub(/(?:\A|\s+)GENERATED\s+ALWAYS\z/i, "")
          not_null = col_rs.read(Int32) == 1
          integer_columns << column_name if column_type.compare("INTEGER", case_insensitive: true).zero?
          default_value = col_rs.read(String?)
          is_primary = col_rs.read(Int32) > 0
          hidden = col_rs.read(Int32)
          decimal = Inspector.decimal_size(column_type)

          column_info = ColumnInfo.new(
            name: column_name,
            type: crystal_type(column_type),
            nullable: !not_null,
            default: default_value,
            primary_key: is_primary,
            auto_increment: false,
            unique: unique_columns.includes?(column_name),
            collation: table_sql.collation(column_name),
            precision: decimal.try(&.first),
            scale: decimal.try(&.last),
            time_of_day: Inspector.time_of_day(column_type).first,
            generated: hidden.zero? ? nil : table_sql.generated(column_name),
            stored: hidden != 2
          )
          table_info.columns << column_info
          note_unread_expression(table_info, column_info) unless hidden.zero?
          note_untyped_collation(table_info, column_info)
        end

        table_info.primary_key = @db.query_all(%(SELECT name FROM pragma_table_info(?) WHERE pk > 0 ORDER BY pk), table_name, as: String)
        mark_rowid_key(table_info, integer_columns)
        read_foreign_keys(table_info)
        table_info.checks.concat(table_sql.checks)
        read_indexes(table_info, table_sql)

        table_info
      end

      # A generated column whose expression could not be read from the table's SQL would be declared as a
      # column that is written.
      private def note_unread_expression(table : TableInfo, column : ColumnInfo) : Nil
        return if column.generated
        table.notes << "column #{column.name.dump} is a generated column whose expression could not be read: it is written as an ordinary column"
      end

      # CQL takes a collation on text columns only; SQLite lets any column name one.
      private def note_untyped_collation(table : TableInfo, column : ColumnInfo) : Nil
        return if column.type == "String"
        column.collation.try do |collation|
          table.notes << "column #{column.name.dump} is written without its collation (#{collation.dump}): it is not text"
        end
      end

      # SQLite keeps a lone key declared exactly `INTEGER` in 64 bits, whatever type declared it.
      ROWID_TYPE = "Int64"

      # A lone primary key declared exactly `INTEGER` is the rowid (or stands for it): never NULL, though the pragma
      # reports it as nullable, and 64 bits wide, though any other `INTEGER` column is read as `Int32`. Any other
      # primary key (`INT`, `INTEGER(11)`, a composite one) takes NULL unless it says NOT NULL and keeps its type, and
      # only the rowid is numbered by SQLite.
      private def mark_rowid_key(table : TableInfo, integer_columns : Array(String)) : Nil
        return unless table.primary_key.size == 1 && integer_columns.includes?(table.primary_key.first)
        table.columns.map! do |column|
          if column.primary_key?
            column.nullable = false
            column.type = ROWID_TYPE
            column.auto_increment = true
          end
          column
        end
      end

      # A foreign key that names no column, to a parent without a primary key, has no columns to report: the
      # dump refuses the table, a lenient reader keeps the rest of it and says so in a note.
      private def read_foreign_keys(table : TableInfo) : Nil
        table.foreign_keys.concat(sqlite_foreign_keys(table.name))
      rescue error : Error
        raise error unless lenient?
        table.notes << error.message.to_s
      end

      # `pragma_foreign_key_list` returns a row per column, sharing an id. The rows are read first, so
      # the primary key lookup never runs inside an open result set.
      private def sqlite_foreign_keys(table_name : String) : Array(ForeignKeyInfo)
        sql = %(SELECT id, "table", "from", "to", on_update, on_delete FROM pragma_foreign_key_list(?) ORDER BY id, seq)
        rows = @db.query_all(sql, table_name, as: {Int64, String, String, String?, String, String})
        position = Hash(Int64, Int32).new(0)
        resolved = rows.map do |(id, referenced_table, column, referenced_column, on_update, on_delete)|
          position[id] += 1
          referenced_column ||= sqlite_primary_key(table_name, referenced_table, position[id])
          {id.to_s, column, referenced_table, referenced_column, rule_name(on_update), rule_name(on_delete)}
        end
        # The id only groups a key's rows: SQLite does not report the name a key was given.
        group_foreign_keys(resolved).map do |key|
          key.name = nil
          key
        end
      end

      # `REFERENCES parents` without a column list points at the parent's primary key.
      private def sqlite_primary_key(table_name : String, referenced_table : String, position : Int32) : String
        sql = %(SELECT name FROM pragma_table_info(?) WHERE pk = ?)
        @db.query_all(sql, referenced_table, position, as: String).first? ||
          raise Error.new("Cannot dump #{table_name}: its foreign key to #{referenced_table} names no column " \
                          "and #{referenced_table} has no primary key column #{position}")
      end

      # Columns of *table_name* under a one-column UNIQUE constraint: the dump writes those `unique: true`.
      # A unique index has a name to keep, so it is written as an index.
      private def sqlite_unique_columns(table_name : String) : Array(String)
        @db.query_all(<<-SQL, table_name, as: String)
          SELECT info.name FROM pragma_index_list(?) AS list JOIN pragma_index_info(list.name) AS info
          WHERE list.origin = 'u' AND info.name IS NOT NULL
          AND (SELECT COUNT(*) FROM pragma_index_info(list.name)) = 1
          SQL
      end

      # `origin` tells a UNIQUE constraint (u) from CREATE INDEX (c); the primary key's index is the key itself.
      private def read_indexes(table : TableInfo, table_sql : SqliteTableSql) : Nil
        list = @db.query_all(%(SELECT name, "unique", origin, partial FROM pragma_index_list(?) ORDER BY seq DESC), table.name,
          as: {String, Int64, String, Int64})
        list.each do |(name, unique, origin, partial)|
          columns = @db.query_all(%(SELECT name FROM pragma_index_info(?) ORDER BY seqno), name, as: String?)
          if origin == "u"
            names = columns.compact
            table.unique_constraints << UniqueInfo.new(names, table_sql.unique_name(names)) if names.size > 1
          elsif origin == "c"
            read_index(table, name, columns, unique == 1, partial == 1)
          end
        end
      end

      private def index_sql(name : String) : String
        @db.query_all("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?", name, as: String?).first? || ""
      end

      private def read_index(table : TableInfo, name : String, columns : Array(String?), unique : Bool, partial : Bool) : Nil
        descending = @db.query_all(%(SELECT COUNT(*) FROM pragma_index_xinfo(?) WHERE key AND "desc"), name, as: Int64).first > 0
        if reason = unwritable_index(descending)
          table.notes << "index #{name.dump} is not dumped: it #{reason}"
        else
          # The pragmas name the columns; an expression and the predicate are only in the statement.
          sql = SqliteTableSql.new(index_sql(name)) if partial || columns.includes?(nil)
          written = sql.try(&.index_keys) || [] of String
          keys = columns.map_with_index { |column, position| column || written[position]? || "" }
          expressions = keys.zip(columns).compact_map { |key, column| key if column.nil? }
          if expressions.any?(&.empty?) || (partial && sql.try(&.index_predicate).nil?)
            table.notes << "index #{name.dump} is not dumped: its statement could not be read"
            return
          end
          table.indexes << IndexInfo.new(name, keys, unique, partial ? sql.try(&.index_predicate) : nil, expressions)
          note_collations(table, name)
        end
      end

      # An index column takes its table column's collation unless it names one, and the pragmas do not tell the
      # two apart: the index is written, with a note that the DSL carries no collation.
      private def note_collations(table : TableInfo, name : String) : Nil
        sql = %(SELECT DISTINCT coll FROM pragma_index_xinfo(?) WHERE key AND coll IS NOT NULL AND coll <> 'BINARY')
        collations = @db.query_all(sql, name, as: String)
        return if collations.empty?
        table.notes << "index #{name.dump} is written without its collation (#{collations.join(", ").dump})"
      end

      # SQLite keeps the declared type name.
      def crystal_type(sql_type : String) : String
        return "BigDecimal" if Inspector.decimal_size(sql_type)
        normalized_type = sql_type.upcase.gsub(/\(\d+\)/, "").strip # without a size such as (255)
        case normalized_type
        when "INTEGER", "INT", "TINYINT", "SMALLINT", "MEDIUMINT" then "Int32"
        when "BIGINT"                                             then "Int64"
        when "INTEGER UNSIGNED", "INT UNSIGNED"                   then "UInt32"
        when "BIGINT UNSIGNED"                                    then "UInt64"
        when "FLOAT"                                              then "Float32"
        when "DOUBLE"                                             then "Float64"
        when "TEXT", "VARCHAR"                                    then "String"
        when "BOOLEAN"                                            then "Bool"
        when "TIMESTAMP"                                          then "Time"
        when "DATE"                                               then "Date"
        when "INTERVAL"                                           then "Time::Span"
        when "BLOB"                                               then "Slice(UInt8)"
        when "JSON"                                               then "JSON::Any"
        else                                                           "String"
        end
      end
    end
  end
end
