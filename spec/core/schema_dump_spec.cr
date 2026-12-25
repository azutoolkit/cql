require "../spec_helper"

# The `table :name do ... end` block of *table* in a dump.
private def dumped_table(content : String, table : String) : String
  content[/^  table :#{table} do\n.*?^  end\n/m]
end

# *name* as a double-quoted SQL identifier.
private def quoted_identifier(name : String) : String
  %("#{name.gsub('"', %(""))}")
end

# Yields a dumper over a fresh SQLite database built by *ddl*, and its URI; deletes the database afterwards.
private def with_sqlite_dump(*ddl : String, &)
  uri = spec_sqlite_uri("schema_dump_#{Random::Secure.hex(4)}.db")
  DB.open(uri) { |db| ddl.each { |sql| db.exec(sql) } }
  dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, uri)
  yield dumper, uri
ensure
  dumper.try(&.close)
  uri.try { |path| File.delete?(path.lchop("sqlite3://")) }
end

# Yields a dumper over the shared PostgreSQL database once *table* exists with *column*; drops the table afterwards.
private def with_postgres_dump(table : String, column : String, &)
  require_postgres!
  DB.open(postgres_database_url, &.exec("CREATE TABLE #{quoted_identifier(table)} (id SERIAL PRIMARY KEY, #{quoted_identifier(column)} TEXT)"))
  begin
    dumper = CQL::SchemaDump.new(CQL::Adapter::Postgres, postgres_database_url)
    yield dumper
  ensure
    dumper.try(&.close)
    DB.open(postgres_database_url, &.exec("DROP TABLE IF EXISTS #{quoted_identifier(table)}"))
  end
end

describe CQL::SchemaDump do
  describe "SQLite schema dumping" do
    it "can dump a SQLite database schema" do
      UserDB.build # Make sure the database exists

      dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, spec_sqlite_uri("user_db.db"))

      # Generate schema content
      schema_content = dumper.generate_schema_content(:TestDB, :test_db)

      # Verify the content contains expected elements
      schema_content.should contain("CQL::Schema.define")
      schema_content.should contain(":test_db")
      schema_content.should contain("CQL::Adapter::SQLite")
      schema_content.should contain("table :users do")
      schema_content.should contain("primary :id, Int64")
      schema_content.should contain("text :name")
      schema_content.should contain("text :email")
      schema_content.should contain("integer :age")
      schema_content.should contain("timestamps")

      dumper.close
    end

    it "opens the content with a given header and keeps the dumped tables" do
      with_sqlite_dump("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)") do |dumper|
        content = dumper.generate_schema_content(:NotesDB, :notes_db, header: "NotesDB = Azu::CQL.schema :notes_db do\n")
        default = dumper.generate_schema_content(:NotesDB, :notes_db)

        content.should start_with("NotesDB = Azu::CQL.schema :notes_db do\n  table :notes do")
        content.should_not contain("CQL::Schema.define")
        content.should end_with(default[default.index!("  table :notes do")..])
        expect_raises(ArgumentError, "header is empty") { dumper.generate_schema_content(:NotesDB, :notes_db, header: " \n") }
      end
    end

    it "writes the file as `crystal tool format` would, so a project's format check passes" do
      notes = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"
      ["CREATE TABLE tags (id INTEGER PRIMARY KEY)", "CREATE VIEW recent AS SELECT * FROM notes"].each do |last|
        with_sqlite_dump(notes, last) do |dumper|
          [dumper.generate_schema_content(:NotesDB, :notes_db),
           dumper.generate_schema_content(:NotesDB, :notes_db, header: "NotesDB = Azu::CQL.schema :notes_db do")].each do |content|
            formatted, failure = IO::Memory.new, IO::Memory.new
            Process.run("crystal", ["tool", "format", "-"], input: IO::Memory.new(content), output: formatted, error: failure)
              .success?.should be_true, failure.to_s
            content.should eq(formatted.to_s)
          end
        end
      end
    end

    it "closes the block right after the header when the database has no table" do
      with_sqlite_dump("PRAGMA user_version = 1") do |dumper|
        dumper.generate_schema_content(:NotesDB, :notes_db, header: "NotesDB = Azu::CQL.schema :notes_db do")
          .should eq("NotesDB = Azu::CQL.schema :notes_db do\nend\n")
      end
    end

    it "can dump schema to file" do
      UserDB.build # Make sure the database exists

      dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, spec_sqlite_uri("user_db.db"))

      test_file = "spec/support/generated_test_schema.cr"
      dumper.dump_to_file(test_file, :TestSchema, :test_schema)

      # Verify file was created and contains expected content
      File.exists?(test_file).should be_true
      content = File.read(test_file)
      content.should contain("TestSchema = CQL::Schema.define")

      # Clean up
      dumper.close
      File.delete(test_file) if File.exists?(test_file)
    end

    it "handles foreign keys correctly" do
      UserDB.build # Make sure the database exists

      dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, spec_sqlite_uri("user_db.db"))

      schema_content = dumper.generate_schema_content(:TestDB, :test_db)

      # Check that foreign keys are included
      schema_content.should contain("foreign_key")
      schema_content.should contain("references:")

      dumper.close
    end

    it "omits the foreign key rules SQLite reports as NO ACTION, and writes the others as CQL's symbols" do
      with_sqlite_dump("CREATE TABLE parents (id INTEGER PRIMARY KEY)",
        "CREATE TABLE children (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES parents (id), " \
        "owner_id INTEGER REFERENCES parents (id) ON DELETE CASCADE ON UPDATE SET NULL)") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:RulesDB, :rules_db), "children")

        table.should contain("    foreign_key [:parent_id], references: :parents, references_columns: [:id]\n")
        table.should contain("    foreign_key [:owner_id], references: :parents, references_columns: [:id], " \
                             "on_delete: :cascade, on_update: :set_null\n")
      end
    end

    it "writes a composite foreign key as one constraint, not one per column" do
      with_sqlite_dump("CREATE TABLE parents (tenant_id INTEGER, id INTEGER, PRIMARY KEY (tenant_id, id))",
        "CREATE TABLE children (id INTEGER PRIMARY KEY, tenant_id INTEGER, parent_id INTEGER, " \
        "FOREIGN KEY (tenant_id, parent_id) REFERENCES parents (tenant_id, id) ON DELETE CASCADE)") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:CompositeDB, :composite_db), "children")

        table.should contain("    foreign_key [:tenant_id, :parent_id], references: :parents, " \
                             "references_columns: [:tenant_id, :id], on_delete: :cascade\n")
        table.scan("foreign_key").size.should eq(1)
      end
    end

    it "points a foreign key declared without a column at the parent's primary key" do
      with_sqlite_dump("CREATE TABLE parents (code INTEGER PRIMARY KEY)",
        "CREATE TABLE children (id INTEGER PRIMARY KEY, parent_code INTEGER REFERENCES parents)") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:ImplicitDB, :implicit_db), "children")

        table.should contain("    foreign_key [:parent_code], references: :parents, references_columns: [:code]\n")
      end
    end

    it "points a composite foreign key declared without columns at the parent's primary key, in key order" do
      with_sqlite_dump("CREATE TABLE parents (y INTEGER, x INTEGER, PRIMARY KEY (x, y))",
        "CREATE TABLE children (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER, " \
        "FOREIGN KEY (a, b) REFERENCES parents)") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:ImplicitDB, :implicit_db), "children")

        table.should contain("    foreign_key [:a, :b], references: :parents, references_columns: [:x, :y]\n")
      end
    end

    it "refuses a foreign key without columns to a parent that has no primary key" do
      with_sqlite_dump("CREATE TABLE parents (code INTEGER)",
        "CREATE TABLE children (id INTEGER PRIMARY KEY, parent_code INTEGER REFERENCES parents)") do |dumper|
        expect_raises(CQL::SchemaDump::Error, "parents has no primary key column 1") do
          dumper.generate_schema_content(:ImplicitDB, :implicit_db)
        end
      end
    end
  end

  describe "PostgreSQL foreign keys" do
    it "writes a composite foreign key as one constraint, with its rules" do
      require_postgres!
      DB.open(postgres_database_url) do |db|
        db.exec("DROP TABLE IF EXISTS dump_fk_children, dump_fk_parents")
        db.exec("CREATE TABLE dump_fk_parents (tenant_id INTEGER, id INTEGER, PRIMARY KEY (tenant_id, id))")
        db.exec("CREATE TABLE dump_fk_children (id SERIAL PRIMARY KEY, tenant_id INTEGER, parent_id INTEGER, " \
                "FOREIGN KEY (tenant_id, parent_id) REFERENCES dump_fk_parents (tenant_id, id) ON DELETE CASCADE ON UPDATE RESTRICT)")
      end
      dumper = CQL::SchemaDump.new(CQL::Adapter::Postgres, postgres_database_url)
      begin
        table = dumped_table(dumper.generate_schema_content(:CompositeDB, :composite_db), "dump_fk_children")

        table.should contain("    foreign_key [:tenant_id, :parent_id], references: :dump_fk_parents, " \
                             "references_columns: [:tenant_id, :id], on_delete: :cascade, on_update: :restrict\n")
        table.scan("foreign_key").size.should eq(1)
      ensure
        dumper.close
        DB.open(postgres_database_url, &.exec("DROP TABLE IF EXISTS dump_fk_children, dump_fk_parents"))
      end
    end
  end

  describe "type mapping" do
    it "maps SQLite types correctly through schema generation" do
      UserDB.build # Make sure the database exists

      dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, spec_sqlite_uri("user_db.db"))

      schema_content = dumper.generate_schema_content(:TestDB, :test_db)

      # Verify that the generated schema contains the correct column methods
      schema_content.should contain("integer")            # From INTEGER columns
      schema_content.should contain("text")               # From TEXT columns
      schema_content.should contain("primary :id, Int64") # Primary key still shows type

      dumper.close
    end
  end

  it "dumps DATE columns as date and TIMESTAMP columns as timestamp" do
    uri = spec_sqlite_uri("schema_dump_dates.db")
    DB.open(uri) do |db|
      db.exec("DROP TABLE IF EXISTS dated_rows")
      db.exec("CREATE TABLE dated_rows (id INTEGER PRIMARY KEY, born_on DATE NOT NULL, seen_at TIMESTAMP NOT NULL)")
    end
    dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, uri)

    content = dumper.generate_schema_content(:DatesDB, :dates_db)

    content.should contain("date :born_on")
    content.should contain("timestamp :seen_at")
  ensure
    dumper.try(&.close)
  end

  it "dumps on a pool of one connection" do
    uri = spec_sqlite_uri("schema_dump_pool_of_one.db")
    DB.open(uri) do |db|
      db.exec("DROP TABLE IF EXISTS pooled_rows")
      db.exec("CREATE TABLE pooled_rows (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES pooled_rows (id))")
    end
    dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, "#{uri}?initial_pool_size=0&max_pool_size=1&checkout_timeout=0.05")

    content = dumper.generate_schema_content(:PooledDB, :pooled_db)

    content.should contain("table :pooled_rows do")
    content.should contain("foreign_key [:parent_id], references: :pooled_rows")
  ensure
    dumper.try(&.close)
  end

  describe "unique constraints" do
    it "writes unique: true for a single-column UNIQUE constraint on SQLite, and a unique index as an index" do
      with_sqlite_dump(
        "CREATE TABLE unique_rows (id TEXT PRIMARY KEY, email TEXT NOT NULL UNIQUE, code TEXT NOT NULL, " \
        "name TEXT NOT NULL, a TEXT NOT NULL, b TEXT NOT NULL, UNIQUE (a, b))",
        "CREATE UNIQUE INDEX unique_rows_code ON unique_rows (code)",
        "CREATE INDEX unique_rows_name ON unique_rows (name)") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:UniqueDB, :unique_db), "unique_rows")

        table.should contain("    text :email, unique: true\n")
        table.should contain("    text :code\n")
        table.should contain("    text :name\n")
        table.should contain("    text :a\n")
        table.should contain(%(    index [:code], unique: true, name: "unique_rows_code"\n))
      end
    end

    it "keeps UNIQUE(version) of the migrations table CQL::Migrator creates" do
      schema = spec_sqlite_schema("schema_dump_migrations_#{Random::Secure.hex(4)}.db")
      CQL::Migrator.new(schema)

      content = CQL::SchemaDump.open(schema, &.generate_schema_content(:MigrationsDB, :migrations_db))

      dumped_table(content, "cql_schema_migrations").should contain("    bigint :version, unique: true\n")
    ensure
      schema.try(&.close)
      schema.try { |opened| File.delete?(opened.uri.lchop("sqlite3://")) }
    end

    it "writes unique: true for a single-column UNIQUE constraint on PostgreSQL, and only for it" do
      require_postgres!
      table_name = "schema_dump_unique_#{Random::Secure.hex(4)}"
      DB.open(postgres_database_url) do |db|
        db.exec("CREATE TABLE #{table_name} (id SERIAL PRIMARY KEY, email TEXT NOT NULL UNIQUE, name TEXT NOT NULL, " \
                "a TEXT NOT NULL, b TEXT NOT NULL, UNIQUE (a, b))")
      end
      dumper = CQL::SchemaDump.new(CQL::Adapter::Postgres, postgres_database_url)

      table = dumped_table(dumper.generate_schema_content(:UniqueDB, :unique_db), table_name)

      table.should contain("    text :email, sql_type: :text, unique: true\n")
      table.should contain("    primary :id, Int32\n")
      {"name", "a", "b"}.each { |column| table.should contain("    text :#{column}, sql_type: :text\n") }
    ensure
      dumper.try(&.close)
      DB.open(postgres_database_url, &.exec("DROP TABLE IF EXISTS #{table_name}")) if table_name
    end
  end

  describe "indexes, unique constraints and checks" do
    it "writes every index, composite UNIQUE and CHECK of a SQLite table" do
      with_sqlite_dump(
        "CREATE TABLE items (id INTEGER PRIMARY KEY, slug TEXT NOT NULL, name TEXT NOT NULL, price INTEGER NOT NULL " \
        "CHECK (price > 0), a INTEGER NOT NULL, b INTEGER NOT NULL, CONSTRAINT uk_a_name UNIQUE (a, name), " \
        "UNIQUE (price, b), CONSTRAINT chk_name CHECK (name <> ')'))",
        "CREATE UNIQUE INDEX idx_items_slug ON items (slug)",
        "CREATE INDEX idx_items_a_b ON items (a, b)",
        "CREATE INDEX by_name ON items (name)") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:ItemsDB, :items_db), "items")

        table.should contain(%(    unique [:a, :name], name: "uk_a_name"\n))
        table.should contain("    unique [:price, :b]\n")
        table.should contain(%(    check "price > 0"\n))
        table.should contain("    check \"name <> ')'\", name: \"chk_name\"\n")
        table.should contain("    index [:slug], unique: true\n")
        table.should contain("    index [:a, :b]\n")
        table.should contain(%(    index [:name], name: "by_name"\n))
      end
    end

    it "writes a composite primary key after its columns, in key order" do
      with_sqlite_dump("CREATE TABLE pairs (x INTEGER NOT NULL, y INTEGER NOT NULL, note TEXT, PRIMARY KEY (y, x))") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:PairsDB, :pairs_db), "pairs")

        table.should contain("    integer :x\n    integer :y\n")
        table.should contain("    primary_key [:y, :x]\n")
        table.should_not contain("    primary ")
        table.should_not contain("unique")
      end
    end

    it "says in a comment which indexes the table DSL cannot write, and writes no index line for them" do
      with_sqlite_dump(
        "CREATE TABLE notes (id INTEGER PRIMARY KEY, a INTEGER NOT NULL, name TEXT NOT NULL)",
        "CREATE INDEX part ON notes (a) WHERE a > 1",
        "CREATE INDEX expr ON notes (lower(name))",
        "CREATE INDEX down ON notes (a DESC)",
        "CREATE INDEX nocase ON notes (name COLLATE NOCASE)") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:NotesDB, :notes_db), "notes")

        table.should contain(%(    index [:a], name: "part", where: "a > 1"\n))
        table.should contain(%(    index ["lower(name)"], name: "expr"\n))
        table.should contain(%(    # index "down" is not dumped: it has a descending column\n))
        table.should contain(%(    index [:name], name: "nocase"\n))
        table.should contain(%(    # index "nocase" is written without its collation ("NOCASE")\n))
        table.scan(/^    index /m).size.should eq(3)
      end
    end

    it "writes a comment that cannot run on to a line of code, whatever the index is named" do
      with_sqlite_dump(
        "CREATE TABLE odd (id INTEGER PRIMARY KEY, a INTEGER NOT NULL)",
        %(CREATE INDEX "x\n    drop_everything" ON odd (a) WHERE a > 1)) do |dumper|
        table = dumped_table(dumper.generate_schema_content(:OddDB, :odd_db), "odd")

        table.lines.count(&.includes?("drop_everything")).should eq(1)
        table.lines.find!(&.includes?("drop_everything")).should start_with("    # the name ")
        table.should contain(%(    index [:a], where: "a > 1"\n))
      end
    end

    it "dumps a generated column and the index on it" do
      with_sqlite_dump(
        "CREATE TABLE gen (id INTEGER PRIMARY KEY, a INTEGER, x INTEGER GENERATED ALWAYS AS (a + 1) VIRTUAL)",
        "CREATE INDEX gen_x ON gen (x)") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:GenDB, :gen_db), "gen")

        table.should contain(%(    integer :x, null: true, generated: "a + 1", stored: false\n))
        table.should contain("    index [:x]")
      end
    end

    it "refuses a generated column whose name is more than a name, like any other column" do
      with_sqlite_dump(
        %(CREATE TABLE gen (id INTEGER PRIMARY KEY, a INTEGER, "x\n    puts 1" INTEGER GENERATED ALWAYS AS (a + 1) VIRTUAL))) do |dumper|
        expect_raises(CQL::SchemaDump::Error, /is not a plain identifier/) { dumper.generate_schema_content(:GenDB, :gen_db) }
      end
    end

    it "does not keep an index name longer than the DDL takes, and says so" do
      name = "i" * 64
      with_sqlite_dump("CREATE TABLE long (id INTEGER PRIMARY KEY, a INTEGER)", "CREATE INDEX #{name} ON long (a)") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:LongDB, :long_db), "long")

        table.should contain("    index [:a]\n")
        table.should contain(%(    # the name "#{name}" of an index is not kept))
      end
    end

    it "keeps a check without the comment that ends it, and a unique constraint's name whatever the case of its columns" do
      with_sqlite_dump("CREATE TABLE trail (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER CHECK(b > 0 -- positive\n), " \
                       "CONSTRAINT uk_trail UNIQUE (A, B))") do |dumper|
        table = dumped_table(dumper.generate_schema_content(:TrailDB, :trail_db), "trail")

        table.should contain(%(    check "b > 0"\n))
        table.should contain(%(    unique [:a, :b], name: "uk_trail"\n))
      end
    end

    it "writes a check's condition as a string literal that interpolates nothing" do
      with_sqlite_dump(%q(CREATE TABLE lit (id INTEGER PRIMARY KEY, a TEXT CHECK (a <> '#{exit 1}" \')))) do |dumper|
        table = dumped_table(dumper.generate_schema_content(:LitDB, :lit_db), "lit")

        table.should contain(%q(    check "a <> '\#{exit 1}\" \\'") + "\n")
      end
    end

    it "writes a lone INTEGER key as Int64, whatever type declared it, and leaves other keys as they are" do
      schema = spec_sqlite_schema("schema_dump_rowid_#{Random::Secure.hex(4)}.db")
      schema.table(:wide) { primary :id, Int64 }
      schema.table(:narrow) { primary :id, Int32 }
      schema.build
      content = CQL::SchemaDump.open(schema, &.generate_schema_content(:RowidDB, :rowid_db))

      dumped_table(content, "wide").should contain("    primary :id, Int64\n")
      dumped_table(content, "narrow").should contain("    primary :id, Int64\n")

      with_sqlite_dump("CREATE TABLE sized (id INT PRIMARY KEY, n INTEGER NOT NULL)",
        "CREATE TABLE pairs (a INTEGER NOT NULL, b INTEGER NOT NULL, PRIMARY KEY (a, b))") do |dumper|
        other = dumper.generate_schema_content(:KeysDB, :keys_db)
        other.should_not contain("Int64")
        dumped_table(other, "sized").should contain("    primary :id, Int32, auto_increment: false\n")
        dumped_table(other, "sized").should contain("    integer :n\n")
        dumped_table(other, "pairs").should contain("    integer :a\n")
      end
    ensure
      schema.try { |opened| opened.close; File.delete?(opened.uri.lchop("sqlite3://")) }
    end

    it "builds a SQLite key the database does not number with its own type again" do
      content = with_sqlite_dump("CREATE TABLE codes (code TEXT PRIMARY KEY)", "CREATE TABLE wide (id BIGINT PRIMARY KEY)",
        "CREATE TABLE counted (id INTEGER PRIMARY KEY AUTOINCREMENT)", &.generate_schema_content(:KeyDB, :key_db))
      dumped_table(content, "codes").should contain("    primary :code, String, auto_increment: false\n")
      dumped_table(content, "wide").should contain("    primary :id, Int64, auto_increment: false\n")
      dumped_table(content, "counted").should contain("    primary :id, Int64\n")

      schema = spec_sqlite_schema("schema_dump_keys_#{Random::Secure.hex(4)}.db")
      schema.table(:codes) { primary :code, String, auto_increment: false }
      schema.table(:wide) { primary :id, Int64, auto_increment: false }
      schema.table(:counted) { primary :id, Int64 }
      schema.build
      schema.exec("INSERT INTO codes (code) VALUES ('abc')")
      again = CQL::SchemaDump.open(schema, &.generate_schema_content(:KeyDB, :key_db))
      %w[codes wide counted].each { |table| dumped_table(again, table).should eq(dumped_table(content, table)) }
      %w[codes wide counted].map { |table| schema.database.columns(table).first.auto_increment? }.should eq([false, false, true])
    ensure
      schema.try { |opened| opened.close; File.delete?(opened.uri.lchop("sqlite3://")) }
    end

    it "reads SQLite's other integer types as integers, and builds such a key as the INTEGER the DSL has for it" do
      content = with_sqlite_dump("CREATE TABLE small (id INT PRIMARY KEY, a TINYINT NOT NULL, b SMALLINT NOT NULL, " \
                                 "c MEDIUMINT NOT NULL, d INT NOT NULL, e INT UNSIGNED NOT NULL)", &.generate_schema_content(:SmallDB, :small_db))
      dumped_table(content, "small").should eq(
        "  table :small do\n    primary :id, Int32, auto_increment: false\n" \
        "    integer :a\n    integer :b\n    integer :c\n    integer :d\n    integer :e\n  end\n")

      schema = spec_sqlite_schema("schema_dump_small_#{Random::Secure.hex(4)}.db")
      schema.table(:small) { primary :id, Int32, auto_increment: false }
      schema.build
      # An INTEGER key is the rowid: a second dump reads it as one.
      dumped_table(CQL::SchemaDump.open(schema, &.generate_schema_content(:SmallDB, :small_db)), "small")
        .should contain("    primary :id, Int64\n")
    ensure
      schema.try { |opened| opened.close; File.delete?(opened.uri.lchop("sqlite3://")) }
    end

    it "reads an INT UNSIGNED column of SQLite as UInt32" do
      with_sqlite_dump("CREATE TABLE sizes (id INTEGER PRIMARY KEY, n INT UNSIGNED)") do |_, uri|
        schema = CQL::Schema.define(:sizes_db, adapter: CQL::Adapter::SQLite, uri: uri) { }
        schema.database.columns(:sizes).map(&.type).should eq(["Int64", "UInt32"])
      ensure
        schema.try(&.close)
      end
    end

    it "dumps a schema to the same text again once that text has built a database" do
      first = with_sqlite_dump(
        "CREATE TABLE owners (id INTEGER PRIMARY KEY, email TEXT NOT NULL UNIQUE)",
        "CREATE TABLE things (id INTEGER PRIMARY KEY, owner_id BIGINT NOT NULL, slug TEXT NOT NULL, price INTEGER NOT NULL, " \
        "a INTEGER NOT NULL, CONSTRAINT uk_things UNIQUE (a, slug), CONSTRAINT price_positive CHECK (price > 0))",
        "CREATE INDEX idx_things_a_price ON things (a, price)",
        "CREATE UNIQUE INDEX things_slug ON things (slug)") do |dumper|
        dumper.generate_schema_content(:RoundDB, :round_db)
      end
      uri = spec_sqlite_uri("schema_dump_round_#{Random::Secure.hex(4)}.db")
      schema = CQL::Schema.define(:round_db, adapter: CQL::Adapter::SQLite, uri: uri) do
        table :owners do
          primary :id, Int64
          text :email, unique: true
        end

        table :things do
          primary :id, Int64
          bigint :owner_id
          text :slug
          integer :price
          integer :a
          unique [:a, :slug], name: "uk_things"
          check "price > 0", name: "price_positive"
          index [:a, :price]
          index [:slug], unique: true, name: "things_slug"
        end
      end
      begin
        schema.owners.create!
        schema.things.create!
        second = CQL::SchemaDump.open(schema, &.generate_schema_content(:RoundDB, :round_db))

        dumped_table(first, "things").should eq(<<-CRYSTAL + "\n")
            table :things do
              primary :id, Int64
              bigint :owner_id
              text :slug
              integer :price
              integer :a
              unique [:a, :slug], name: "uk_things"
              check "price > 0", name: "price_positive"
              index [:a, :price]
              index [:slug], unique: true, name: "things_slug"
            end
          CRYSTAL
        dumped_table(second, "things").should eq(dumped_table(first, "things"))
        dumped_table(second, "owners").should eq(dumped_table(first, "owners"))
      ensure
        schema.close
        File.delete?(uri.lchop("sqlite3://"))
      end
    end

    it "reads the checks of a SQLite CREATE TABLE: nested parentheses, quoted text, comments, names" do
      sql = <<-SQL
        CREATE TABLE "t" (
          a INTEGER CHECK (a > 0), -- CHECK (never)
          b TEXT CONSTRAINT b_len CHECK (length(b) < (10 + 1)),
          "check" TEXT DEFAULT 'CHECK (no)',
          CONSTRAINT "q" CHECK (b <> ')' AND b <> '('), /* CHECK (no) */
          CONSTRAINT uk UNIQUE (a, b), UNIQUE (b, a),
          CONSTRAINT [br k] UNIQUE (`a`, "id"), CONSTRAINT `tick``s` CHECK(a /* no ) */ < 9)
        )
        SQL
      scanned = CQL::SchemaDump::SqliteTableSql.new(sql)

      scanned.checks.map { |check| {check.condition, check.name} }
        .should eq([{"a > 0", nil}, {"length(b) < (10 + 1)", "b_len"}, {"b <> ')' AND b <> '('", "q"},
                    {"a   < 9", "tick`s"}])
      scanned.unique_name(["A", "ID"]).should eq("br k")
      scanned.unique_name(["a", "b"]).should eq("uk")
      scanned.unique_name(["b", "a"]).should be_nil
    end

    it "writes them on PostgreSQL, constraints with their names and a composite key in key order" do
      require_postgres!
      DB.open(postgres_database_url) do |db|
        db.exec("DROP TABLE IF EXISTS dump_ix_items, dump_ix_pairs")
        db.exec("CREATE TABLE dump_ix_items (id SERIAL PRIMARY KEY, email TEXT NOT NULL UNIQUE, slug TEXT NOT NULL, " \
                "name TEXT NOT NULL, price INTEGER NOT NULL, a INTEGER NOT NULL, b INTEGER NOT NULL, slug_id INTEGER NOT NULL, " \
                "CONSTRAINT dump_ix_uk UNIQUE (a, name), CONSTRAINT dump_ix_price CHECK (price > 0))")
        db.exec("CREATE UNIQUE INDEX idx_dump_ix_items_slug ON dump_ix_items (slug)")
        db.exec("CREATE UNIQUE INDEX referenced ON dump_ix_items (slug_id)")
        db.exec("CREATE INDEX by_a_b ON dump_ix_items (b, a)")
        db.exec("CREATE INDEX ix_part ON dump_ix_items (a) WHERE a > 1")
        db.exec("CREATE INDEX ix_expr ON dump_ix_items (lower(name))")
        db.exec("CREATE INDEX ix_down ON dump_ix_items (a DESC)")
        db.exec("CREATE INDEX ix_hash ON dump_ix_items USING hash (name)")
        db.exec("CREATE INDEX ix_incl ON dump_ix_items (a) INCLUDE (b)")
        db.exec("CREATE INDEX ix_ops ON dump_ix_items (name text_pattern_ops)")
        db.exec("CREATE INDEX ix_nulls ON dump_ix_items (a NULLS FIRST)")
        db.exec(%(CREATE INDEX ix_coll ON dump_ix_items (name COLLATE "C")))
        db.exec(%(CREATE INDEX ix_coll_expr ON dump_ix_items ((lower(name) COLLATE "C"))))
        db.exec("ALTER TABLE dump_ix_items ADD CONSTRAINT ix_excl EXCLUDE USING btree (b WITH =)")
        db.exec("CREATE TABLE dump_ix_pairs (x INTEGER NOT NULL, y INTEGER NOT NULL, r int4range, PRIMARY KEY (y, x), " \
                "FOREIGN KEY (x) REFERENCES dump_ix_items (slug_id), EXCLUDE USING gist (r WITH &&))")
      end
      begin
        dumper = CQL::SchemaDump.new(CQL::Adapter::Postgres, postgres_database_url)
        content = dumper.generate_schema_content(:IxDB, :ix_db)
        table = dumped_table(content, "dump_ix_items")

        table.should contain("    text :email, sql_type: :text, unique: true\n")
        table.should contain(%(    unique [:a, :name], name: "dump_ix_uk"\n))
        table.should contain(%(    check "(price > 0)", name: "dump_ix_price"\n))
        table.should contain("    index [:slug], unique: true\n")
        table.should contain(%(    index [:b, :a], name: "by_a_b"\n))
        table.should contain(%(    index [:slug_id], unique: true, name: "referenced"\n))
        table.scan(/^    index /m).size.should eq(5)
        table.should contain(%(    # index "ix_ops" is not dumped: it is invalid, or has INCLUDE columns, an operator class or a collation of its own\n))
        table.should contain(%(    # index "ix_nulls" is not dumped: it sorts NULLs first\n))
        table.should contain(%(    # index "ix_coll" is not dumped: it is invalid, or has INCLUDE columns, an operator class or a collation of its own\n))
        table.should contain(%(    # index "ix_coll_expr" is not dumped: it is invalid, or has INCLUDE columns, an operator class or a collation of its own\n))
        table.should contain(%(    # index "ix_excl" is not dumped: it backs an exclusion constraint\n))
        table.should contain(%(    index [:a], name: "ix_part", where: "(a > 1)"\n))
        table.should contain(%(    index ["lower(name)"], name: "ix_expr"\n))
        table.should contain(%(    # index "ix_down" is not dumped: it has a descending column\n))
        table.should contain(%(    # index "ix_hash" is not dumped: it uses hash\n))
        table.should contain(%(    # index "ix_incl" is not dumped: it is invalid, or has INCLUDE columns, an operator class or a collation of its own\n))
        pairs = dumped_table(content, "dump_ix_pairs")
        pairs.should contain("    integer :x\n    integer :y\n")
        pairs.should contain("    primary_key [:y, :x]\n")
        pairs.should contain(%(    # index "dump_ix_pairs_r_excl" is not dumped: it backs an exclusion constraint\n))
      ensure
        dumper.try(&.close)
        DB.open(postgres_database_url, &.exec("DROP TABLE IF EXISTS dump_ix_items, dump_ix_pairs"))
      end
    end

    it "tells MySQL's TEXT types and declared lengths from the VARCHAR(255) of a String" do
      inspector = CQL::SchemaDump::MysqlInspector
      %w[text TEXT tinytext mediumtext longtext].all? { |type| inspector.text_type?(type) }.should be_true
      ["varchar(255)", "char(36)", "json", "enum('text')"].any? { |type| inspector.text_type?(type) }.should be_false
      ["varchar(1000)", "VARCHAR(40)", "varchar(255)", "char(36)", "text"].map { |type| inspector.varchar_size(type) }
        .should eq([1000, 40, nil, nil, nil])
      inspector.text_capacity_note("page", "longtext").should eq(
        %(column "page" is LONGTEXT in the database and is written as TEXT: the table DSL has no word for it))
      inspector.text_capacity_note("body", "text").should be_nil
      inspector.text_capacity_note("title", "varchar(255)").should be_nil
    end

    it "tells a MySQL key that counts itself from one that does not" do
      inspector = CQL::SchemaDump::MysqlInspector
      ["auto_increment", "AUTO_INCREMENT"].all? { |extra| inspector.auto_increment?(extra) }.should be_true
      [nil, "", "DEFAULT_GENERATED", "STORED GENERATED"].any? { |extra| inspector.auto_increment?(extra) }.should be_false
    end

    it "reads the expressions of MySQL's generated columns from SHOW CREATE TABLE" do
      statement = <<-'SQL'
        CREATE TABLE `names` (
          `id` bigint NOT NULL AUTO_INCREMENT,
          `a` varchar(50) DEFAULT NULL COMMENT 'it''s GENERATED ALWAYS AS (no) STORED',
          `kind` enum('x','GENERATED ALWAYS AS (no) STORED') DEFAULT NULL,
          `spaced` varchar(255) GENERATED ALWAYS AS (concat(`a`,_utf8mb4' ',`a`)) STORED NOT NULL,
          `quoted` varchar(255) CHARACTER SET latin1 COLLATE latin1_bin GENERATED ALWAYS AS (concat(`a`,_utf8mb4'it\'s :) c:\\new\né "(" ')) VIRTUAL COMMENT ') STORED',
          `twice` int GENERATED ALWAYS AS ((`od``d)` * 2)) VIRTUAL,
          `od``d)` int DEFAULT NULL,
          PRIMARY KEY (`id`)
        ) ENGINE=InnoDB
        SQL
      found = CQL::SchemaDump::MysqlInspector.generated_columns(statement)
      found.transform_values(&.last).should eq({"spaced" => true, "quoted" => false, "twice" => false})
      found["spaced"].first.should eq("concat(`a`,_utf8mb4' ',`a`)")
      found["quoted"].first.should eq(<<-'SQL')
        concat(`a`,_utf8mb4'it\'s :) c:\\new\né "(" ')
        SQL
      found["twice"].first.should eq("(`od``d)` * 2)")
    end

    it "refuses a generated MySQL column whose expression it could not read" do
      inspector = CQL::SchemaDump::MysqlInspector
      found = {"total" => {"(`n` * 2)", true}}
      inspector.generated_column(found, "t", "total", "STORED GENERATED").should eq({"(`n` * 2)", true})
      [nil, "", "auto_increment", "DEFAULT_GENERATED"].each { |extra| inspector.generated_column(found, "t", "n", extra).should be_nil }
      expect_raises(CQL::SchemaDump::Error, %(Cannot dump table "t": could not read the expression of the generated column "lost")) do
        inspector.generated_column(found, "t", "lost", "VIRTUAL GENERATED")
      end
    end

    it "sorts MySQL's index rows: unique on one column, unique on several, plain, and the ones it leaves out" do
      rows = [
        {"PRIMARY", 0_i64, "id", 0_i64, "A", "BTREE"},
        {"by_a_b", 1_i64, "a", 0_i64, "A", "BTREE"}, {"by_a_b", 1_i64, "b", 0_i64, "A", "BTREE"},
        {"email", 0_i64, "email", 0_i64, "A", "BTREE"},
        {"fk_owner", 1_i64, "owner_id", 0_i64, "A", "BTREE"},
        {"team_id", 1_i64, "team_id", 0_i64, "A", "BTREE"},
        {"ix_owner", 1_i64, "owner_id", 0_i64, "A", "BTREE"},
        {"ix_down", 1_i64, "a", 0_i64, "D", "BTREE"},
        {"ix_expr", 1_i64, nil, 0_i64, "A", "BTREE"},
        {"ix_prefix", 1_i64, "name", 1_i64, "A", "BTREE"},
        {"ix_text", 1_i64, "name", 0_i64, nil, "FULLTEXT"},
        {"uk_a_name", 0_i64, "a", 0_i64, "A", "BTREE"}, {"uk_a_name", 0_i64, "name", 0_i64, "A", "BTREE"},
      ] of CQL::SchemaDump::MysqlInspector::IndexRow
      sorted = CQL::SchemaDump::MysqlInspector.classify(rows, {"fk_owner" => ["owner_id"], "kids_ibfk_1" => ["team_id"]})

      sorted.unique_columns.should eq(["email"])
      sorted.unique_constraints.map { |unique| {unique.columns, unique.name} }.should eq([{["a", "name"], "uk_a_name"}])
      sorted.indexes.map { |index| {index.name, index.columns, index.unique?} }.should eq([{"by_a_b", ["a", "b"], false}, {"ix_owner", ["owner_id"], false}])
      sorted.notes.should eq([
        %(index "ix_down" is not dumped: it has a descending column),
        %(index "ix_expr" is not dumped: it indexes an expression),
        %(index "ix_prefix" is not dumped: it indexes a prefix of a column),
        %(index "ix_text" is not dumped: it uses fulltext),
      ])
    end
  end

  describe ".open" do
    it "returns the block's value and closes the dumper's connections" do
      pending!("needs /proc/self/fd") unless FileHandles.supported?
      UserDB.build
      db_file = UserDB.uri.lchop("sqlite3://")
      before = FileHandles.count(db_file)

      content = CQL::SchemaDump.open(UserDB, &.generate_schema_content(:TestDB, :test_db))

      content.should contain("table :users do")
      FileHandles.count(db_file).should eq(before)
    end
  end

  describe "the uri: line" do
    it "reads DATABASE_URL and falls back to the URI without its password" do
      require_postgres!
      uri = URI.parse(postgres_database_url)
      uri.query = "sslmode=disable&password=qp_leak"
      dumper = CQL::SchemaDump.new(CQL::Adapter::Postgres, uri.to_s)
      secret = uri.password
      uri.password = nil
      uri.query = "sslmode=disable"

      content = dumper.generate_schema_content(:AppDB, :app_db)

      content.should contain("  uri: ENV.fetch(\"DATABASE_URL\", #{uri.to_s.inspect})) do\n")
      content.should_not contain("qp_leak")
      secret.try { |password| content.should_not contain(":#{password}@") }
    ensure
      dumper.try(&.close)
    end

    it "writes the fallback and the variable name as escaped Crystal string literals" do
      uri = spec_sqlite_uri(%(schema_dump_q"uote_#{Random::Secure.hex(4)}.db))
      dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, uri)

      content = dumper.generate_schema_content(:AppDB, :app_db, env_var: "A\#{x}\"")
      content.should contain("ENV.fetch(#{"A\#{x}\"".inspect}, #{uri.inspect})) do\n")
    ensure
      dumper.try(&.close)
      uri.try { |written| File.delete?(URI.parse(written).path) }
    end

    it "keeps a SQLite URI without credentials as the fallback" do
      dir = File.join(Dir.tempdir, "schema_dump_uri_#{Random::Secure.hex(4)}")
      Dir.mkdir_p(File.join(dir, "db"))
      content = Dir.cd(dir) do
        dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, "sqlite3://./db/app.db")
        dumper.generate_schema_content(:AppDB, :app_db).tap { dumper.close }
      end

      content.should contain("  uri: ENV.fetch(\"DATABASE_URL\", \"sqlite3://./db/app.db\")) do\n")
    ensure
      dir.try { |path| FileUtils.rm_rf(path) }
    end

    it "keeps only known non-secret query parameters in the fallback" do
      base = spec_sqlite_uri("schema_dump_params_#{Random::Secure.hex(4)}.db")
      dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, base + "?sslmode=require&sslpassword=sslpw_leak&Password=pw_leak" \
                                                                "&api_key=key_leak&app.token=token_leak&options=opts_leak&application_name=my%20app")

      content = dumper.generate_schema_content(:AppDB, :app_db)

      content.should contain("  uri: ENV.fetch(\"DATABASE_URL\", #{(base + "?sslmode=require&application_name=my%20app").inspect})) do\n")
      %w[sslpw_leak pw_leak key_leak token_leak opts_leak].each { |secret| content.should_not contain(secret) }
    ensure
      dumper.try(&.close)
      base.try { |written| File.delete?(URI.parse(written).path) }
    end

    it "splits the fallback query on ; as well as &, and matches only ASCII parameter names" do
      base = spec_sqlite_uri("schema_dump_separators_#{Random::Secure.hex(4)}.db")
      query = "?sslmode=require;password=pw_leak&application_name=app;api_key=key_leak&health_chec\u212A_after=k_leak"
      dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, base + query)

      content = dumper.generate_schema_content(:AppDB, :app_db)

      content.should contain("  uri: ENV.fetch(\"DATABASE_URL\", #{(base + "?sslmode=require&application_name=app").inspect})) do\n")
      %w[pw_leak key_leak k_leak].each { |secret| content.should_not contain(secret) }
    ensure
      dumper.try(&.close)
      base.try { |written| File.delete?(URI.parse(written).path) }
    end

    it "drops the URL fragment from the fallback" do
      base = spec_sqlite_uri("schema_dump_fragment_#{Random::Secure.hex(4)}.db")
      dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, base + "?sslmode=require#frag_leak")

      content = dumper.generate_schema_content(:AppDB, :app_db)

      content.should contain("  uri: ENV.fetch(\"DATABASE_URL\", #{(base + "?sslmode=require").inspect})) do\n")
      content.should_not contain("frag_leak")
    ensure
      dumper.try(&.close)
      base.try { |written| File.delete?(URI.parse(written).path) }
    end

    it "reads the environment variable dump_to_file is given, DATABASE_URL by default" do
      uri = spec_sqlite_uri("schema_dump_env_#{Random::Secure.hex(4)}.db")
      file = File.join(Dir.tempdir, "schema_dump_env_#{Random::Secure.hex(4)}.cr")
      dumper = CQL::SchemaDump.new(CQL::Adapter::SQLite, uri)

      dumper.dump_to_file(file, :AppDB, :app_db, env_var: "ANALYTICS_DATABASE_URL")
      File.read(file).should contain("  uri: ENV.fetch(\"ANALYTICS_DATABASE_URL\", #{uri.inspect})) do\n")
      dumper.dump_to_file(file, :AppDB, :app_db)
      File.read(file).should contain("  uri: ENV.fetch(\"DATABASE_URL\", #{uri.inspect})) do\n")
    ensure
      dumper.try(&.close)
      file.try { |path| File.delete?(path) }
      uri.try { |written| File.delete?(URI.parse(written).path) }
    end
  end

  describe "names read from the database" do
    it "refuses a table name that is not a plain identifier before writing anything, and runs nothing else" do
      table = "x); DROP TABLE decoy; --"
      file = File.join(Dir.tempdir, "schema_dump_decoy_#{Random::Secure.hex(4)}.cr")
      with_sqlite_dump("CREATE TABLE decoy (id INTEGER PRIMARY KEY)",
        "CREATE TABLE #{quoted_identifier(table)} (id INTEGER PRIMARY KEY, decoy_id INTEGER REFERENCES decoy (id))") do |dumper, uri|
        expect_raises(CQL::SchemaDump::Error, table.inspect) { dumper.dump_to_file(file, :DecoyDB, :decoy_db) }

        File.exists?(file).should be_false
        DB.open(uri, &.query_all("SELECT name FROM sqlite_master WHERE name = 'decoy'", as: String)).should eq(["decoy"])
      end
    ensure
      file.try { |path| File.delete?(path) }
    end

    it "refuses a column name that is not a plain identifier, naming the column and its table" do
      column = "note TEXT, injected TEXT)--"
      with_sqlite_dump("CREATE TABLE notes (id INTEGER PRIMARY KEY, #{quoted_identifier(column)} TEXT)") do |dumper|
        error = expect_raises(CQL::SchemaDump::Error, column.inspect) { dumper.generate_schema_content(:NotesDB, :notes_db) }

        error.message.to_s.should contain("notes")
      end
    end

    it "refuses a foreign key whose column, referenced table or referenced column is not a plain identifier" do
      {"my col"            => "%s INTEGER REFERENCES parents (id)",
       "parents (id)); --" => "parent_id INTEGER REFERENCES %s (id)",
       "their col"         => "parent_id INTEGER REFERENCES parents (%s)"}.each do |name, column|
        with_sqlite_dump("CREATE TABLE children (id INTEGER PRIMARY KEY, #{column % quoted_identifier(name)})") do |dumper|
          expect_raises(CQL::SchemaDump::Error, name.inspect) { dumper.generate_schema_content(:ChildrenDB, :children_db) }
        end
      end
    end

    it "writes table and column names in letters of any script as symbols" do
      with_sqlite_dump("CREATE TABLE café (id INTEGER PRIMARY KEY, naïve TEXT NOT NULL)") do |dumper|
        dumper.generate_schema_content(:CafeDB, :cafe_db).should contain("  table :café do\n    primary :id, Int64\n    text :naïve\n")
      end
    end

    it "refuses a PostgreSQL table name that is not a plain identifier" do
      require_postgres!
      table = "t(id int);DROP TABLE decoy;--#{Random::Secure.hex(4)}"
      DB.open(postgres_database_url, &.exec("CREATE TABLE #{quoted_identifier(table)} (id SERIAL PRIMARY KEY)"))
      dumper = CQL::SchemaDump.new(CQL::Adapter::Postgres, postgres_database_url)

      expect_raises(CQL::SchemaDump::Error, table.inspect) { dumper.generate_schema_content(:NamesDB, :names_db) }
    ensure
      dumper.try(&.close)
      table.try { |name| DB.open(postgres_database_url, &.exec("DROP TABLE IF EXISTS #{quoted_identifier(name)}")) }
    end
  end

  describe "names the dumped schema could not build, or that read as another name" do
    it "refuses a foreign key name that CQL::Identifier rejects, as the foreign key DDL validates it with it" do
      {"ü_id"      => "%s INTEGER REFERENCES parents (id)",
       "könig"     => "parent_id INTEGER REFERENCES %s (id)",
       "schlüssel" => "parent_id INTEGER REFERENCES parents (%s)"}.each do |name, column|
        with_sqlite_dump("CREATE TABLE children (id INTEGER PRIMARY KEY, #{column % name})") do |dumper|
          error = expect_raises(CQL::SchemaDump::Error, name.dump) { dumper.generate_schema_content(:ChildrenDB, :children_db) }

          error.message.to_s.should contain("children")
        end
      end
    end

    it "refuses a name that is not valid UTF-8 with an Error naming its table, not the regex's ArgumentError" do
      column = String.new(Bytes[0x61, 0xFF, 0x62])
      with_sqlite_dump("CREATE TABLE notes (id INTEGER PRIMARY KEY, #{quoted_identifier(column)} TEXT)") do |dumper|
        expect_raises(CQL::SchemaDump::Error, "notes") { dumper.generate_schema_content(:NotesDB, :notes_db) }
      end
    end

    it "refuses a column name holding an invisible Hangul filler, which reads as the name without it" do
      {'ㅤ', 'ﾠ', 'ᅟ', 'ᅠ'}.each do |filler|
        with_sqlite_dump("CREATE TABLE notes (id INTEGER PRIMARY KEY, #{quoted_identifier("a#{filler}")} TEXT)") do |dumper|
          error = expect_raises(CQL::SchemaDump::Error, "notes") { dumper.generate_schema_content(:NotesDB, :notes_db) }
          error.message.to_s.should contain("a\\u#{filler.ord.to_s(16).upcase}") # escaped, so the message shows it
        end
      end
    end

    it "refuses a name that is not in NFC, which reads as its composed form" do
      with_sqlite_dump("CREATE TABLE notes (id INTEGER PRIMARY KEY, #{quoted_identifier("\u1100\u1161")} TEXT)") do |dumper|
        expect_raises(CQL::SchemaDump::Error, "notes") { dumper.generate_schema_content(:NotesDB, :notes_db) }
      end
    end
  end

  describe "names the unquoted DDL reads as other SQL or folds into another name" do
    it "refuses a SQLite column named constraint in any case, which the DDL reads as a table constraint" do
      {"constraint", "CONSTRAINT", "Constraint"}.each do |column|
        with_sqlite_dump("CREATE TABLE notes (id INTEGER PRIMARY KEY, #{quoted_identifier(column)} TEXT)") do |dumper|
          error = expect_raises(CQL::SchemaDump::Error, column.dump) { dumper.generate_schema_content(:NotesDB, :notes_db) }
          error.message.to_s.should contain(%("notes"))
        end
      end
      with_sqlite_dump("CREATE TABLE Notes (id INTEGER PRIMARY KEY, Title TEXT)") do |dumper|
        dumper.generate_schema_content(:NotesDB, :notes_db).should contain("text :Title") # SQLite keeps the case
      end
    end

    it "refuses a PostgreSQL column named like, read as a LIKE clause, and a name with an uppercase letter, folded" do
      suffix = Random::Secure.hex(4)
      {"likes_#{suffix}" => {"like", "like"}, "Users_#{suffix}" => {"note", "Users_#{suffix}"},
       "emails_#{suffix}" => {"Email", "Email"}}.each do |table, (column, refused)|
        with_postgres_dump(table, column) do |dumper|
          error = expect_raises(CQL::SchemaDump::Error, refused.dump) { dumper.generate_schema_content(:NamesDB, :names_db) }
          error.message.to_s.should contain(table.dump)
        end
      end
    end

    it "folds an unquoted name as each database does" do
      CQL::Adapter::SQLite.dialect.fold_unquoted_name("Users").should eq("Users")
      CQL::Adapter::Postgres.dialect.fold_unquoted_name("Émail_Users").should eq("Émail_users") # A-Z only in UTF-8
      CQL::Adapter::CockroachDB.dialect.fold_unquoted_name("Émail_Users").should eq("émail_users")
      CQL::Adapter::CockroachDB.dialect.fold_unquoted_name("lıke").should eq("like") # dotless i folds to i
      CQL::Adapter::CockroachDB.dialect.fold_unquoted_name("LİKE").should eq("like")
    end

    it "dumps a lowercase PostgreSQL table and keyword column" do
      table = "schema_dump_keys_#{Random::Secure.hex(4)}"
      with_postgres_dump(table, "key") do |dumper|
        dumped_table(dumper.generate_schema_content(:KeysDB, :keys_db), table).should contain("    text :key, sql_type: :text, null: true\n")
      end
    end

    it "dumps keyword columns SQLite builds unquoted, and the dumped DSL builds a table that has them" do
      schema = spec_sqlite_schema("schema_dump_keywords_#{Random::Secure.hex(4)}.db")
      schema.table :keywords do
        primary :id, Int64
        text :key
        text :first
      end
      schema.build

      DB.open(schema.uri, &.query_all("SELECT name FROM pragma_table_info('keywords')", as: String)).should eq(%w[id key first])
      dumped_table(CQL::SchemaDump.open(schema, &.generate_schema_content(:KeywordDB, :keyword_db)), "keywords")
        .should eq("  table :keywords do\n    primary :id, Int64\n    text :key\n    text :first\n  end\n")
    ensure
      schema.try { |opened| opened.close; File.delete?(opened.uri.lchop("sqlite3://")) }
    end
  end

  describe "error handling" do
    it "raises error for invalid database connection" do
      expect_raises(CQL::SchemaDump::Error, "Failed to connect to database") do
        CQL::SchemaDump.new(CQL::Adapter::SQLite, "sqlite3://nonexistent/path/database.db")
      end
    end
  end

  describe "the inspector each dialect names" do
    reader = CQL::SchemaDump::BoundReader.new(UserDB)

    it "is the dialect's own, CockroachDB sharing PostgreSQL's" do
      {CQL::Adapter::SQLite, CQL::Adapter::Postgres, CQL::Adapter::CockroachDB, CQL::Adapter::MySql}
        .map(&.dialect.schema_inspector(reader).class)
        .should eq({CQL::SchemaDump::SqliteInspector, CQL::SchemaDump::PostgresInspector,
                    CQL::SchemaDump::PostgresInspector, CQL::SchemaDump::MysqlInspector})
    end

    it "reads column types as the database reports them" do
      types = {CQL::Adapter::SQLite => "BIGINT", CQL::Adapter::Postgres => "double precision",
               CQL::Adapter::MySql => "tinyint(1)"}
      types.map { |adapter, type| adapter.dialect.schema_inspector(reader).crystal_type(type) }
        .should eq ["Int64", "Float64", "Bool"]
    end

    it "reads a PostgreSQL type name in any case, and a SQLite or MySQL one without its size" do
      {CQL::Adapter::Postgres => "Double Precision", CQL::Adapter::SQLite => "varchar(255)", CQL::Adapter::MySql => "BIGINT(20)"}
        .map { |adapter, type| adapter.dialect.schema_inspector(reader).crystal_type(type) }
        .should eq ["Float64", "String", "Int64"]
    end

    it "reads a type it does not know as String" do
      {CQL::Adapter::SQLite, CQL::Adapter::Postgres, CQL::Adapter::MySql}
        .map(&.dialect.schema_inspector(reader).crystal_type("geometry")).should eq({"String", "String", "String"})
    end
  end
end

# The column queries as each server needs them; validation/migration_dsl_live_spec.cr runs them on live servers.
describe "the inspectors' column queries" do
  it "casts DATA_TYPE to a sized CHAR, which the MySQL driver reads from MySQL 8 (an unsized cast stays long text)" do
    CQL::SchemaDump::MysqlInspector::COLUMN_OPTIONS_SQL.should contain("CAST(DATA_TYPE AS CHAR(64))")
  end

  it "casts the precisions to int4, which CockroachDB reports as INT8" do
    sql = CQL::SchemaDump::PostgresInspector::COLUMNS_SQL
    %w[datetime_precision numeric_precision numeric_scale].each { |column| sql.should contain("#{column}::int4") }
  end
end
