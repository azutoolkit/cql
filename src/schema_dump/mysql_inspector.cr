require "./inspector"

module CQL
  class SchemaDump
    # :nodoc:
    # Reads the current MySQL database with `SHOW TABLES`, `DESCRIBE` and `INFORMATION_SCHEMA`. Each query
    # finishes before the next starts, so one connection is enough.
    class MysqlInspector < Inspector
      def initialize(db : Reader, @dialect : Expression::MySqlDialect)
        super(db)
      end

      def tables : Array(TableInfo)
        table_names = @db.query_all("SHOW TABLES", as: String)
        table_names.map do |table_name|
          table_info = TableInfo.new(table_name)

          # Get columns
          @db.query_each("DESCRIBE #{@dialect.quote_identifier(table_name)}") do |col_rs|
            column_name = col_rs.read(String)
            column_type = col_rs.read(String)
            nullable = col_rs.read(String) == "YES"
            key = col_rs.read(String?)
            default_value = col_rs.read(String?)
            _extra = col_rs.read(String?)

            is_primary = key == "PRI"

            column_info = ColumnInfo.new(
              name: column_name,
              type: crystal_type(column_type),
              nullable: nullable,
              default: default_value,
              primary_key: is_primary
            )
            table_info.columns << column_info
          end

          table_info.foreign_keys.concat(mysql_foreign_keys(table_name))

          table_info
        end
      end

      # The rules are in REFERENTIAL_CONSTRAINTS; KEY_COLUMN_USAGE has the columns, in key order.
      private def mysql_foreign_keys(table_name : String) : Array(ForeignKeyInfo)
        rows = @db.query_all(<<-SQL, table_name, as: {String, String, String, String, String, String})
          SELECT kcu.CONSTRAINT_NAME, kcu.COLUMN_NAME, kcu.REFERENCED_TABLE_NAME, kcu.REFERENCED_COLUMN_NAME,
                 rc.UPDATE_RULE, rc.DELETE_RULE
          FROM INFORMATION_SCHEMA.KEY_COLUMN_USAGE kcu
          JOIN INFORMATION_SCHEMA.REFERENTIAL_CONSTRAINTS rc
            ON rc.CONSTRAINT_SCHEMA = kcu.CONSTRAINT_SCHEMA
            AND rc.CONSTRAINT_NAME = kcu.CONSTRAINT_NAME
            AND rc.TABLE_NAME = kcu.TABLE_NAME
          WHERE kcu.TABLE_SCHEMA = DATABASE()
          AND rc.CONSTRAINT_SCHEMA = DATABASE()
          AND kcu.TABLE_NAME = ?
          AND kcu.REFERENCED_TABLE_NAME IS NOT NULL
          ORDER BY kcu.CONSTRAINT_NAME, kcu.ORDINAL_POSITION
          SQL
        group_foreign_keys(rows.map do |(name, column, referenced_table, referenced_column, on_update, on_delete)|
          {name, column, referenced_table, referenced_column, rule_name(on_update), rule_name(on_delete)}
        end)
      end

      # `DESCRIBE` reports the type with its size.
      def crystal_type(sql_type : String) : String
        normalized_type = sql_type.upcase.gsub(/\(\d+\)/, "").strip # without a size such as (255)
        case normalized_type
        when "INT"             then "Int32"
        when "BIGINT"          then "Int64"
        when "INT UNSIGNED"    then "UInt32"
        when "BIGINT UNSIGNED" then "UInt64"
        when "FLOAT"           then "Float32"
        when "DOUBLE"          then "Float64"
        when "VARCHAR", "TEXT" then "String"
        when "TINYINT"         then "Bool"
        when "DATETIME"        then "Time"
        when "DATE"            then "Date"
        when "TIME"            then "Time::Span"
        when "BLOB"            then "Slice(UInt8)"
        when "JSON"            then "JSON::Any"
        else                        "String"
        end
      end
    end
  end
end
