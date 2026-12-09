require "./inspector"

module CQL
  class SchemaDump
    # :nodoc:
    # Reads a SQLite database through its pragmas. Each query finishes before the next starts, so one
    # connection is enough.
    class SqliteInspector < Inspector
      def tables : Array(TableInfo)
        table_names = @db.query_all("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'", as: String)
        table_names.map do |table_name|
          table_info = TableInfo.new(table_name)
          unique_columns = sqlite_unique_columns(table_name)

          # Get columns
          @db.query_each(%(SELECT name, type, "notnull", dflt_value, pk FROM pragma_table_info(?)), table_name) do |col_rs|
            column_name = col_rs.read(String)
            column_type = col_rs.read(String)
            not_null = col_rs.read(Int32) == 1
            default_value = col_rs.read(String?)
            is_primary = col_rs.read(Int32) == 1

            column_info = ColumnInfo.new(
              name: column_name,
              type: crystal_type(column_type),
              nullable: !not_null,
              default: default_value,
              primary_key: is_primary,
              unique: unique_columns.includes?(column_name)
            )
            table_info.columns << column_info
          end

          table_info.foreign_keys.concat(sqlite_foreign_keys(table_name))

          table_info
        end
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
        group_foreign_keys(resolved)
      end

      # `REFERENCES parents` without a column list points at the parent's primary key.
      private def sqlite_primary_key(table_name : String, referenced_table : String, position : Int32) : String
        sql = %(SELECT name FROM pragma_table_info(?) WHERE pk = ?)
        @db.query_all(sql, referenced_table, position, as: String).first? ||
          raise Error.new("Cannot dump #{table_name}: its foreign key to #{referenced_table} names no column " \
                          "and #{referenced_table} has no primary key column #{position}")
      end

      # Columns of *table_name* that a one-column, non-partial unique index (or UNIQUE constraint) covers,
      # the primary key's excluded: the dump writes those `unique: true`.
      private def sqlite_unique_columns(table_name : String) : Array(String)
        @db.query_all(<<-SQL, table_name, as: String)
          SELECT info.name FROM pragma_index_list(?) AS list JOIN pragma_index_info(list.name) AS info
          WHERE list."unique" AND list.origin <> 'pk' AND NOT list.partial AND info.name IS NOT NULL
          AND (SELECT COUNT(*) FROM pragma_index_info(list.name)) = 1
          SQL
      end

      # SQLite keeps the declared type name.
      def crystal_type(sql_type : String) : String
        normalized_type = sql_type.upcase.gsub(/\(\d+\)/, "").strip # without a size such as (255)
        case normalized_type
        when "INTEGER"          then "Int32"
        when "BIGINT"           then "Int64"
        when "INTEGER UNSIGNED" then "UInt32"
        when "BIGINT UNSIGNED"  then "UInt64"
        when "FLOAT"            then "Float32"
        when "DOUBLE"           then "Float64"
        when "TEXT", "VARCHAR"  then "String"
        when "BOOLEAN"          then "Bool"
        when "TIMESTAMP"        then "Time"
        when "DATE"             then "Date"
        when "INTERVAL"         then "Time::Span"
        when "BLOB"             then "Slice(UInt8)"
        when "JSON"             then "JSON::Any"
        else                         "String"
        end
      end
    end
  end
end
