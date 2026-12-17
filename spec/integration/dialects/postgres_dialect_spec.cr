require "../spec_helper"

module Expression
  describe PostgresDialect do
    describe "#placeholder_format" do
      it "uses $n format for placeholders" do
        dialect = PostgresDialect.new
        dialect.placeholder_format(0).should eq("$0")
        dialect.placeholder_format(5).should eq("$5")
        dialect.placeholder_format(99).should eq("$99")
      end

      it "formats boundary and large indexes as $n" do
        dialect = PostgresDialect.new
        {-1, 0, 1, 9, 1023, 5000}.each do |index|
          dialect.placeholder_format(index).should eq("$#{index}")
        end
      end

      it "numbers more than ten bound parameters $1..$12 in order" do
        generator = Generator.new(CQL::Adapter::Postgres)
        values = (1..12).to_a
        sql, params = Northwind.query.from(:customers).select(:name).where { customers.id.in(values) }.to_sql(generator)

        sql.should end_with("WHERE customers.id IN (#{(1..12).map { |index| "$#{index}" }.join(", ")})")
        params.should eq(values.map { |value| value.as(DB::Any) })
      end
    end

    describe "#max_bind_params" do
      it "allows 32767 bound parameters, the most every driver accepts" do
        CQL::Adapter::Postgres.dialect.max_bind_params.should eq(32767)
      end
    end

    describe "#structure_dump" do
      it "returns what pg_dump prints, run against the URI's server, user, password and database" do
        FakeExecutable.with("pg_dump", %(echo "CREATE TABLE users ();"; printf '%s\n' "$@"; echo "PGPASSWORD=$PGPASSWORD")) do
          PostgresDialect.new.structure_dump(URI.parse("postgres://user:pass@db.example:5433/mydb")).should eq([
            "CREATE TABLE users ();",
            "--no-comments", "--schema-only", "--username=user", "--dbname=mydb", "--host=db.example", "--port=5433",
            "PGPASSWORD=pass",
          ].join("\n") + "\n")
        end
      end

      it "passes the URI's sslmode, sslrootcert, sslcert and sslkey in PGSSL* variables and ignores its other query parameters" do
        FakeExecutable.with("pg_dump", %(printf '%s\n' "$@" "PGSSLMODE=$PGSSLMODE" "PGSSLROOTCERT=$PGSSLROOTCERT" "PGSSLCERT=$PGSSLCERT" "PGSSLKEY=$PGSSLKEY")) do
          query = "sslmode=verify-full&sslrootcert=/certs/ca.pem&sslcert=/certs/client.pem&sslkey=/certs/client.key&pool_size=5"
          PostgresDialect.new.structure_dump(URI.parse("postgres://user@db.example/mydb?#{query}")).should eq([
            "--no-comments", "--schema-only", "--username=user", "--dbname=mydb", "--host=db.example",
            "PGSSLMODE=verify-full", "PGSSLROOTCERT=/certs/ca.pem", "PGSSLCERT=/certs/client.pem", "PGSSLKEY=/certs/client.key",
          ].join("\n") + "\n")
        end
      end

      it "passes an IPv6 host without brackets and leaves out what the URI does not name" do
        FakeExecutable.with("pg_dump", %(printf '%s\n' "$@")) do
          PostgresDialect.new.structure_dump(URI.parse("postgres://user@[::1]/mydb")).should end_with("--host=::1\n")
          PostgresDialect.new.structure_dump(URI.parse("postgres://user@/mydb")).should end_with("--dbname=mydb\n")
        end
      end

      it "leaves out the user the URI does not name, and refuses a URI without a database" do
        FakeExecutable.with("pg_dump", %(printf '%s\n' "$@")) do
          PostgresDialect.new.structure_dump(URI.parse("postgres://localhost/mydb"))
            .should eq("--no-comments\n--schema-only\n--dbname=mydb\n--host=localhost\n")
          expect_raises(CQL::Error, "names no database") do
            PostgresDialect.new.structure_dump(URI.parse("postgres://user@localhost"))
          end
        end
      end

      it "raises CQL::Error when pg_dump is not installed" do
        FakeExecutable.with_empty_path do
          expect_raises(CQL::Error, "pg_dump could not be run") do
            PostgresDialect.new.structure_dump(URI.parse("postgres://user@localhost/mydb"))
          end
        end
      end

      it "raises with pg_dump's error output when it fails" do
        FakeExecutable.with("pg_dump", %(echo "connection refused" >&2; exit 1)) do
          expect_raises(CQL::Error, "pg_dump failed: connection refused") do
            PostgresDialect.new.structure_dump(URI.parse("postgres://user@localhost/mydb"))
          end
        end
      end
    end

    describe "#auto_increment_primary_key" do
      it "generates PostgreSQL-specific IDENTITY syntax" do
        dialect = PostgresDialect.new
        column = CQL::PrimaryKey(Int32).new(:id, auto_increment: true)

        result = dialect.auto_increment_primary_key(column, "INTEGER")
        result.should eq("id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY")

        # Test without auto_increment (no IDENTITY generation)
        column = CQL::PrimaryKey(Int32).new(:id, auto_increment: false)
        result = dialect.auto_increment_primary_key(column, "INTEGER")
        result.should eq("id INTEGER PRIMARY KEY")
      end
    end

    describe "#rename_column" do
      it "uses PostgreSQL syntax for renaming columns" do
        dialect = PostgresDialect.new
        # PostgreSQL doesn't need column type for renaming
        result = dialect.rename_column("users", "email", "email_address", nil)
        result.should eq("RENAME COLUMN email TO email_address")
      end
    end

    describe "#modify_column" do
      it "uses ALTER COLUMN TYPE syntax" do
        dialect = PostgresDialect.new
        result = dialect.modify_column("users", "email", "VARCHAR(100)")
        result.should eq("ALTER COLUMN email TYPE VARCHAR(100)")
      end
    end

    describe "#define_column" do
      it "handles PostgreSQL-specific default values" do
        dialect = PostgresDialect.new

        # Test boolean default
        result = dialect.define_column("active", "BOOLEAN", true, true, false, false)
        result.should eq("active BOOLEAN DEFAULT TRUE")

        # Test timestamp default
        time = Time.utc(2023, 1, 1, 12, 0, 0)
        result = dialect.define_column("created_at", "TIMESTAMP", time, false, false, true)
        result.should contain("DEFAULT '2023-01-01 12:00:00.000'")
        result.should contain("NOT NULL")
      end
    end

    describe "#format_returning" do
      it "supports RETURNING clause" do
        dialect = PostgresDialect.new

        # Single column
        result = dialect.format_returning(["id"])
        result.should eq(" RETURNING id")

        # Multiple columns
        result = dialect.format_returning(["id", "name", "email"])
        result.should eq(" RETURNING id, name, email")

        # Empty columns
        result = dialect.format_returning([] of String)
        result.should eq("")
      end
    end

    describe "#format_update_returning" do
      it "supports RETURNING clause for UPDATE" do
        dialect = PostgresDialect.new

        result = dialect.format_update_returning(["id", "updated_at"])
        result.should eq(" RETURNING id, updated_at")
      end
    end

    describe "#format_delete_returning" do
      it "supports RETURNING clause for DELETE" do
        dialect = PostgresDialect.new

        result = dialect.format_delete_returning(["id"])
        result.should eq(" RETURNING id")
      end
    end

    describe "complex operations" do
      it "handles complex column definitions" do
        dialect = PostgresDialect.new

        # Column with multiple constraints
        result = dialect.define_column(
          "email",
          "VARCHAR(255)",
          nil,
          false, # not null
          true,  # unique
          false
        )

        result.should eq("email VARCHAR(255) NOT NULL UNIQUE")
      end

      it "handles string escaping in default values" do
        dialect = PostgresDialect.new

        # Test string with single quotes
        result = dialect.define_column(
          "description",
          "TEXT",
          "It's a test",
          true,
          false,
          false
        )

        result.should eq("description TEXT DEFAULT 'It''s a test'")
      end
    end

    describe "edge cases" do
      it "handles empty inputs gracefully" do
        dialect = PostgresDialect.new

        # Empty column list for index
        result = dialect.create_index("idx_test", "users", [] of String, false)
        result.should eq("CREATE INDEX idx_test ON users ()")

        # Empty returning columns
        result = dialect.format_returning([] of String)
        result.should eq("")
      end

      it "handles special characters in identifiers" do
        dialect = PostgresDialect.new

        # Table name with special characters
        result = dialect.create_table_prefix("user-data")
        result.should eq("CREATE TABLE IF NOT EXISTS user-data")

        # In a real implementation, you might want to quote identifiers
        # that contain special characters or match reserved words
      end
    end
  end
end
