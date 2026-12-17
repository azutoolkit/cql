require "./inspector"

module CQL
  class SchemaDump
    # :nodoc:
    # Reads the current schema of a PostgreSQL (or CockroachDB) database from `information_schema` and
    # the `pg_*` catalogs. Each query finishes before the next starts, so one connection is enough.
    class PostgresInspector < Inspector
      # One row per column of a table ($1), in the order of the table. CockroachDB reports the precisions as
      # INT8 and PostgreSQL as INT4: they are cast so both read as Int32.
      COLUMNS_SQL = <<-SQL
        SELECT column_name, data_type, is_nullable, column_default, is_identity,
               collation_name, datetime_precision::int4, numeric_precision::int4, numeric_scale::int4,
               (SELECT col_description(att.attrelid, att.attnum) FROM pg_attribute att
                WHERE att.attrelid = (quote_ident(table_schema) || '.' || quote_ident(table_name))::regclass
                  AND att.attname = column_name AND NOT att.attisdropped),
               (SELECT format_type(att.atttypid, att.atttypmod) FROM pg_attribute att
                WHERE att.attrelid = (quote_ident(table_schema) || '.' || quote_ident(table_name))::regclass
                  AND att.attname = column_name AND NOT att.attisdropped),
               (SELECT CASE WHEN en.nspname = current_schema() THEN et.typname::text
                            ELSE en.nspname || '.' || et.typname END
                FROM pg_attribute att
                JOIN pg_type ct ON ct.oid = att.atttypid
                JOIN pg_type et ON et.oid = CASE WHEN ct.typcategory = 'A' THEN ct.typelem ELSE ct.oid END
                JOIN pg_namespace en ON en.oid = et.typnamespace
                WHERE att.attrelid = (quote_ident(table_schema) || '.' || quote_ident(table_name))::regclass
                  AND att.attname = column_name AND NOT att.attisdropped AND et.typtype = 'e'),
               CASE WHEN is_generated = 'ALWAYS' THEN generation_expression END
        FROM information_schema.columns
        WHERE table_schema = current_schema() AND table_name = $1
        ORDER BY ordinal_position
        SQL

      def table_names : Array(String)
        @db.query_all(<<-SQL, as: String)
          SELECT table_name
          FROM information_schema.tables
          WHERE table_schema = current_schema()
          AND table_type = 'BASE TABLE'
          ORDER BY table_name
          SQL
      end

      # `pg_get_viewdef` ends the query with a semicolon.
      def views : Array(ViewInfo)
        rows = @db.query_all(<<-SQL, as: {String, String, Bool})
          SELECT viewname::text, definition, false FROM pg_views WHERE schemaname = current_schema()
          UNION ALL
          SELECT matviewname::text, definition, true FROM pg_matviews WHERE schemaname = current_schema()
          ORDER BY 1
          SQL
        rows.map { |(name, definition, materialized)| ViewInfo.new(name, definition.strip.rchop(';'), materialized) }
      end

      def enums : Array(EnumInfo)
        rows = @db.query_all(<<-SQL, as: {String, String?})
          SELECT t.typname::text, e.enumlabel::text
          FROM pg_type t
          JOIN pg_namespace n ON n.oid = t.typnamespace
          LEFT JOIN pg_enum e ON e.enumtypid = t.oid
          WHERE n.nspname = current_schema() AND t.typtype = 'e'
          ORDER BY t.typname, e.enumsortorder
          SQL
        rows.group_by(&.first).map { |name, labels| EnumInfo.new(name, labels.compact_map(&.last)) }
      end

      def extensions : Array(String)
        @db.query_all("SELECT extname::text FROM pg_extension ORDER BY extname", as: String)
      end

      def namespaces : Array(String)
        @db.query_all(<<-SQL, as: String)
          SELECT nspname::text FROM pg_namespace
          WHERE nspname NOT LIKE 'pg\\_%' AND nspname NOT IN ('information_schema', 'crdb_internal')
          ORDER BY nspname
          SQL
      end

      def read_table(table_name : String) : TableInfo
        table_info = TableInfo.new(table_name)
        primary_keys = @db.query_all(<<-SQL, table_name, as: String)
            SELECT kcu.column_name::text FROM information_schema.table_constraints tc
            JOIN information_schema.key_column_usage kcu
            ON tc.constraint_name = kcu.constraint_name
            AND tc.table_schema = kcu.table_schema
            AND tc.table_name = kcu.table_name
            WHERE tc.table_schema = current_schema()
            AND tc.table_name = $1
            AND tc.constraint_type = 'PRIMARY KEY'
            ORDER BY kcu.ordinal_position
            SQL
        unique_columns, unique_constraints = postgres_unique_constraints(table_name)
        table_info.primary_key = primary_keys
        table_info.comment = @db.query_all(<<-SQL, table_name, as: String?).first?
            SELECT obj_description(c.oid, 'pg_class') FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = current_schema() AND c.relname = $1 AND c.relkind IN ('r', 'p')
            SQL
        table_info.unique_constraints.concat(unique_constraints)

        # Get columns
        @db.query_each(COLUMNS_SQL, table_name) do |col_rs|
          column_name = col_rs.read(String)
          column_type = col_rs.read(String)
          nullable = col_rs.read(String) == "YES"
          default_value = col_rs.read(String?)
          identity = col_rs.read(String) == "YES"
          collation = col_rs.read(String?)
          digits = col_rs.read(Int32?)
          numeric_precision = col_rs.read(Int32?)
          numeric_scale = col_rs.read(Int32?)
          decimal = column_type == "numeric"
          comment = col_rs.read(String?)
          array = column_type == "ARRAY"
          formatted = col_rs.read(String?)
          # A column of an enum type, or an array of one, is a string to CQL; the catalog names the type.
          enum_type = col_rs.read(String?)
          generated = col_rs.read(String?)
          # An array reports no size of its own: `format_type` writes its element, `numeric(4,1)[]`.
          if enum_type
            column_type = "character varying"
            default_value = self.class.enum_default(default_value)
          elsif array && formatted
            column_type = formatted.rchop("[]")
            digits, numeric_precision, numeric_scale = self.class.element_size(column_type)
            column_type = column_type.sub(/\(.*?\)/, "")
            decimal = column_type == "numeric"
          end
          time_of_day = column_type == "time without time zone"

          column_info = ColumnInfo.new(
            name: column_name,
            type: crystal_type(column_type),
            nullable: nullable,
            default: default_value,
            primary_key: primary_keys.includes?(column_name),
            unique: unique_columns.includes?(column_name),
            sql_type: column_type == "text" ? SQLType::Text : (column_type == "timestamp with time zone" ? SQLType::Timestamptz : nil),
            auto_increment: identity || !!default_value.try(&.starts_with?("nextval(")),
            collation: collation,
            comment: comment,
            precision: decimal ? numeric_precision : self.class.timestamp_precision(column_type, digits),
            scale: decimal && numeric_precision ? numeric_scale : nil,
            array: array,
            time_of_day: time_of_day,
            enum_type: enum_type,
            generated: generated
          )
          table_info.columns << column_info
        end

        mark_virtual_columns(table_info) if table_info.columns.any?(&.generated)
        table_info.foreign_keys.concat(postgres_foreign_keys(table_name))
        read_constraint_states(table_info)
        read_checks(table_info)
        read_indexes(table_info)

        table_info
      end

      # PostgreSQL 18 also has generated columns computed when read (`attgenerated` is `v`); before it every
      # one is stored. Asked only for a table that has a generated column, so a catalog without the
      # column (PostgreSQL 11, which has none to ask about) is never asked.
      private def mark_virtual_columns(table : TableInfo) : Nil
        virtual = @db.query_all(<<-SQL, table.name, as: String)
          SELECT attname::text FROM pg_attribute
          WHERE attrelid = (quote_ident(current_schema()) || '.' || quote_ident($1))::regclass
            AND NOT attisdropped AND attgenerated = 'v'
          SQL
        table.columns.map! { |column| virtual.includes?(column.name) ? column.tap(&.stored=(false)) : column }
      end

      # PostgreSQL reports an enum column's default as `'fine'::mood`: the label is the default, and the cast
      # would not survive being declared again.
      def self.enum_default(reported : String?) : String?
        return reported unless reported && (label = reported.match(/\A'((?:[^']|'')*)'::[^']+\z/))
        label[1].gsub("''", "'")
      end

      # A timestamp's fractional digits when they are not the 6 PostgreSQL keeps by default; dates and
      # intervals report digits of their own, which are not a column option.
      def self.timestamp_precision(data_type : String, digits : Int32?) : Int32?
        digits if (data_type.starts_with?("timestamp") || data_type == "time without time zone") && digits != 6
      end

      # What an array's element type, as `format_type` writes it, says in parentheses: the fractional
      # digits of a time or timestamp, or a numeric's precision and scale.
      def self.element_size(element_type : String) : {Int32?, Int32?, Int32?}
        match = element_type.match(/\((\d+)(?:,(\d+))?\)/) || return {nil, nil, nil}
        return {nil, match[1].to_i, match[2]?.try(&.to_i) || 0} if element_type.starts_with?("numeric")
        {match[1].to_i, nil, nil}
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

      # What `pg_constraint` says beyond a definition: a deferrable foreign key, and a foreign key or a
      # check that was added without validation.
      private def read_constraint_states(table : TableInfo) : Nil
        rows = @db.query_all(<<-SQL, table.name, as: {String, Bool, Bool, Bool})
          SELECT con.conname::text, con.condeferrable, con.condeferred, con.convalidated
          FROM pg_constraint con
          JOIN pg_class rel ON rel.oid = con.conrelid
          JOIN pg_namespace ns ON ns.oid = rel.relnamespace
          WHERE con.contype IN ('f', 'c') AND ns.nspname = current_schema() AND rel.relname = $1
          ORDER BY con.conname
          SQL
        deferrable = {} of String => String
        rows.each do |(name, can_defer, deferred, validated)|
          deferrable[name] = deferred ? "deferred" : "immediate" if can_defer
          table.notes << "constraint #{name.dump} was added without validation (NOT VALID): validate_foreign_key or validate_check checks its rows" unless validated
        end
        table.foreign_keys.map! do |key|
          key.deferrable = key.name.try { |name| deferrable[name]? }
          key
        end
      end

      private POSTGRES_RULES = {"a" => "no_action", "r" => "restrict", "c" => "cascade", "n" => "set_null", "d" => "set_default"}

      private def postgres_rule(table_name : String, code : String) : String
        POSTGRES_RULES.fetch(code) { raise Error.new("Cannot dump #{table_name}: unknown foreign key action #{code.inspect}") }
      end

      # UNIQUE constraints, columns in key order: a one-column one is the column's `unique: true`. A unique index
      # that no constraint owns has a name to keep, so `read_indexes` writes it as an index.
      private def postgres_unique_constraints(table_name : String) : {Array(String), Array(UniqueInfo)}
        group_unique_constraints(@db.query_all(<<-SQL, table_name, as: {String, String}))
          SELECT con.conname::text, att.attname::text
          FROM pg_constraint con
          JOIN pg_class rel ON rel.oid = con.conrelid
          JOIN pg_namespace ns ON ns.oid = rel.relnamespace
          JOIN generate_subscripts(con.conkey, 1) AS pos(i) ON true
          JOIN pg_attribute att ON att.attrelid = con.conrelid AND att.attnum = con.conkey[pos.i]
          WHERE con.contype = 'u' AND ns.nspname = current_schema() AND rel.relname = $1
          ORDER BY con.conname, pos.i
          SQL
      end

      # `pg_get_constraintdef` gives `CHECK ((price > 0))`, with NOT VALID or NO INHERIT after it when they apply.
      # A check that was not validated is still the table's check (`read_constraint_states` notes it).
      private def read_checks(table : TableInfo) : Nil
        rows = @db.query_all(<<-SQL, table.name, as: {String, String})
          SELECT con.conname::text, pg_get_constraintdef(con.oid)
          FROM pg_constraint con
          JOIN pg_class rel ON rel.oid = con.conrelid
          JOIN pg_namespace ns ON ns.oid = rel.relnamespace
          WHERE con.contype = 'c' AND ns.nspname = current_schema() AND rel.relname = $1
          ORDER BY con.conname
          SQL
        rows.each do |(name, definition)|
          if condition = definition.rchop(" NOT VALID").match(/\ACHECK \((.*)\)\z/m).try(&.[1])
            table.checks << CheckInfo.new(condition, name)
          else
            table.notes << "check constraint #{name.dump} is not dumped: the table DSL cannot write #{definition.dump}"
          end
        end
      end

      # One row per key column of each index no primary key or UNIQUE constraint owns (a foreign key names the
      # index it references, which is still an index to dump); an expression has no column (attname is NULL) and is read as text, like the predicate of a partial index.
      # Its text leaves a collation out, so one that is not the database default (oid 100) is not dumped.
      private def read_indexes(table : TableInfo) : Nil
        rows = @db.query_all(<<-SQL, table.name, as: {String, Bool, String?, Bool, Bool, String, String, String?, String})
          SELECT ic.relname::text, i.indisunique, pg_get_expr(i.indpred, i.indrelid),
                 i.indisvalid AND i.indnatts = i.indnkeyatts AND NOT EXISTS (
                   SELECT 1 FROM unnest(i.indclass::oid[]) AS used(oid) JOIN pg_opclass oc ON oc.oid = used.oid
                   WHERE NOT oc.opcdefault)
                 AND COALESCE(i.indcollation[pos.k] = a.attcollation, i.indcollation[pos.k] IN (0, 100)),
                 EXISTS (SELECT 1 FROM pg_constraint con WHERE con.conindid = i.indexrelid AND con.contype = 'x'),
                 am.amname::text, i.indoption::text, a.attname::text, pg_get_indexdef(i.indexrelid, pos.k + 1, false)
          FROM pg_index i
          JOIN pg_class c ON c.oid = i.indrelid
          JOIN pg_namespace n ON n.oid = c.relnamespace
          JOIN pg_class ic ON ic.oid = i.indexrelid
          JOIN pg_am am ON am.oid = ic.relam
          JOIN generate_series(0, i.indnkeyatts - 1) AS pos(k) ON true
          LEFT JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[pos.k] AND a.attnum > 0
          WHERE n.nspname = current_schema() AND c.relname = $1 AND NOT i.indisprimary
          AND NOT EXISTS (SELECT 1 FROM pg_constraint con WHERE con.conindid = i.indexrelid AND con.contype IN ('p', 'u'))
          ORDER BY ic.relname, pos.k
          SQL
        rows.group_by(&.first).each do |name, columns|
          _, unique, predicate, _, exclusion, method, options, _, _ = columns.first
          other = "backs an exclusion constraint" if exclusion
          other ||= "uses #{method}" unless method == "btree"
          other ||= "is invalid, or has INCLUDE columns, an operator class or a collation of its own" unless columns.all?(&.[3])
          other ||= "sorts NULLs first" if options.split.any?("2")
          # Bit 1 of a column's indoption is DESC, bit 2 NULLS FIRST.
          if reason = unwritable_index(options.split.any? { |option| option.to_i.bit(0) == 1 }, other)
            table.notes << "index #{name.dump} is not dumped: it #{reason}"
          else
            # A key without a column is an expression: its text, as pg_get_indexdef writes that key.
            expressions = columns.compact_map { |column| column[8] if column[7].nil? }
            keys = columns.map { |column| column[7] || column[8] }
            table.indexes << IndexInfo.new(name, keys, unique, predicate, expressions)
          end
        end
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
        when "interval", "time without time zone"                                   then "Time::Span"
        when "bytea"                                                                then "Slice(UInt8)"
        when "jsonb", "json"                                                        then "JSON::Any"
        when "numeric"                                                              then "BigDecimal"
        else                                                                             "String"
        end
      end
    end
  end
end
