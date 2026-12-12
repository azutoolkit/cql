require "./postgres_dialect"

module Expression
  # CockroachDB speaks the PostgreSQL wire protocol and SQL, so everything is
  # inherited; only what differs is overridden.
  class CockroachDialect < PostgresDialect
    def display_name : String
      "CockroachDB"
    end

    # Every letter is lowercased, and the Turkish dotted and dotless capital and small i fold to `i`.
    def fold_unquoted_name(name : String) : String
      name.gsub({'İ' => 'i', 'ı' => 'i'}).downcase.unicode_normalize(:nfc)
    end

    # Schema changes in an explicit transaction are not atomic (recent versions also commit the
    # transaction first, through `autocommit_before_ddl`).
    def supports_transactional_ddl? : Bool
      false
    end

    # Every index build is online, and `CONCURRENTLY` is only accepted for compatibility: it is left out.
    def concurrent_index? : Bool
      false
    end

    def drop_index_concurrently(index_name : String, table_name : String) : String
      drop_index(index_name, table_name)
    end

    # No advisory locks: concurrent migrators are not serialised.
    def migration_lock_sql : String?
      nil
    end

    def maintenance_database : String
      "defaultdb"
    end

    # CockroachDB has no `WITH (FORCE)`: it drops a database whatever is connected to it.
    def drop_database_sql(name : String, force : Bool = false) : String
      "DROP DATABASE IF EXISTS #{quote_identifier(name)} CASCADE"
    end

    # pg_dump does not work against CockroachDB.
    def structure_dump(uri : URI) : String
      raise CQL::DialectError.new("CockroachDB", "pg_dump-style structure dumps", "Run `SHOW CREATE ALL TABLES` instead.")
    end

    def structure_load(schema : CQL::Schema, path : String) : Nil
      raise CQL::DialectError.new("CockroachDB", "loading a structure file", "Run it with `cockroach sql --file` instead.")
    end
  end
end
