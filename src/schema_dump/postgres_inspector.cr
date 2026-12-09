require "./inspector"

module CQL
  class SchemaDump
    # :nodoc:
    # Reads the current schema of a PostgreSQL (or CockroachDB) database from `information_schema` and
    # the `pg_*` catalogs. Each query finishes before the next starts, so one connection is enough.
    class PostgresInspector < Inspector
      def tables : Array(TableInfo)
        table_names = @db.query_all(<<-SQL, as: String)
          SELECT table_name
          FROM information_schema.tables
          WHERE table_schema = current_schema()
          AND table_type = 'BASE TABLE'
          ORDER BY table_name
          SQL
        table_names.map do |table_name|
          table_info = TableInfo.new(table_name)
          primary_keys = @db.query_all(<<-SQL, table_name, as: String)
            SELECT kcu.column_name FROM information_schema.table_constraints tc
            JOIN information_schema.key_column_usage kcu
            ON tc.constraint_name = kcu.constraint_name
            AND tc.table_schema = kcu.table_schema
            AND tc.table_name = kcu.table_name
            WHERE tc.table_schema = current_schema()
            AND tc.table_name = $1
            AND tc.constraint_type = 'PRIMARY KEY'
            SQL
          unique_columns = postgres_unique_columns(table_name)

          # Get columns
          @db.query_each(<<-SQL, table_name) do |col_rs|
            SELECT column_name, data_type, is_nullable, column_default, is_identity
            FROM information_schema.columns
            WHERE table_schema = current_schema() AND table_name = $1
            ORDER BY ordinal_position
            SQL
            column_name = col_rs.read(String)
            column_type = col_rs.read(String)
            nullable = col_rs.read(String) == "YES"
            default_value = col_rs.read(String?)
            identity = col_rs.read(String) == "YES"

            column_info = ColumnInfo.new(
              name: column_name,
              type: crystal_type(column_type),
              nullable: nullable,
              default: default_value,
              primary_key: primary_keys.includes?(column_name),
              unique: unique_columns.includes?(column_name),
              sql_type: column_type == "text" ? SQLType::Text : (column_type == "timestamp with time zone" ? SQLType::Timestamptz : nil),
              auto_increment: identity || !!default_value.try(&.starts_with?("nextval("))
            )
            table_info.columns << column_info
          end

          table_info.foreign_keys.concat(postgres_foreign_keys(table_name))

          table_info
        end
      end

      # pg_constraint keeps a key's columns and the columns they reference as two parallel arrays.
      private def postgres_foreign_keys(table_name : String) : Array(ForeignKeyInfo)
        rows = @db.query_all(<<-SQL, table_name, as: {String, String, String, String, String, String})
          SELECT con.conname::text, att.attname::text, ref.relname::text, refatt.attname::text,
                 con.confupdtype::text, con.confdeltype::text
          FROM pg_constraint con
          JOIN pg_class rel ON rel.oid = con.conrelid
          JOIN pg_namespace ns ON ns.oid = rel.relnamespace
          JOIN pg_class ref ON ref.oid = con.confrelid
          JOIN generate_subscripts(con.conkey, 1) AS pos(i) ON true
          JOIN pg_attribute att ON att.attrelid = con.conrelid AND att.attnum = con.conkey[pos.i]
          JOIN pg_attribute refatt ON refatt.attrelid = con.confrelid AND refatt.attnum = con.confkey[pos.i]
          WHERE con.contype = 'f' AND ns.nspname = current_schema() AND rel.relname = $1
          ORDER BY con.conname, pos.i
          SQL
        group_foreign_keys(rows.map do |(name, column, referenced_table, referenced_column, on_update, on_delete)|
          {name, column, referenced_table, referenced_column, postgres_rule(table_name, on_update), postgres_rule(table_name, on_delete)}
        end)
      end

      private POSTGRES_RULES = {"a" => "no_action", "r" => "restrict", "c" => "cascade", "n" => "set_null", "d" => "set_default"}

      private def postgres_rule(table_name : String, code : String) : String
        POSTGRES_RULES.fetch(code) { raise Error.new("Cannot dump #{table_name}: unknown foreign key action #{code.inspect}") }
      end

      # Columns of *table_name* that a one-column, non-partial unique index (or UNIQUE constraint) covers,
      # the primary key's excluded: the dump writes those `unique: true`.
      private def postgres_unique_columns(table_name : String) : Array(String)
        @db.query_all(<<-SQL, table_name, as: String)
          SELECT a.attname FROM pg_index i
          JOIN pg_class c ON c.oid = i.indrelid
          JOIN pg_namespace n ON n.oid = c.relnamespace
          JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
          WHERE n.nspname = current_schema() AND c.relname = $1
          AND i.indisunique AND i.indisvalid AND NOT i.indisprimary AND i.indnatts = 1 AND i.indpred IS NULL
          SQL
      end

      # `information_schema` spells types out in lower case.
      def crystal_type(sql_type : String) : String
        downcase_type = sql_type.downcase
        case downcase_type
        when "integer"                                                              then "Int32"
        when "bigint"                                                               then "Int64"
        when "real"                                                                 then "Float32"
        when "double precision"                                                     then "Float64"
        when "character varying", "varchar", "text"                                 then "String"
        when "boolean"                                                              then "Bool"
        when "timestamp without time zone", "timestamp", "timestamp with time zone" then "Time"
        when "uuid"                                                                 then "UUID"
        when "date"                                                                 then "Date"
        when "interval"                                                             then "Time::Span"
        when "bytea"                                                                then "Slice(UInt8)"
        when "jsonb", "json"                                                        then "JSON::Any"
        else                                                                             "String"
        end
      end
    end
  end
end
