require "../spec_helper"

abstract class ConstraintSpecMigration < CQL::BaseMigration
end

class ConstraintSpecChange < ConstraintSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    add_foreign_key :cst_bookings, :room_id, references: :cst_rooms, deferrable: :deferred, validate: false
    validate_foreign_key :cst_bookings, columns: :room_id
    add_check :cst_bookings, "seats > 0", validate: false
    validate_check :cst_bookings, "seats > 0"
    add_exclusion :cst_bookings, "USING btree (room_id WITH =)", name: :one_booking_per_room
  end
end

private def constraint_schema(adapter : CQL::Adapter, name : Symbol, deferrable : Symbol? = nil) : CQL::Schema
  schema = case adapter
           in .sq_lite?
             CQL::Schema.new(name, "sqlite3://%3Amemory%3A?initial_pool_size=0", adapter)
           in .my_sql?
             CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter,
               source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
           in .postgres?, .cockroach_db?
             CQL::Schema.new(name, "postgres://localhost:1/none?initial_pool_size=0", adapter)
           end
  constraint_tables(schema, deferrable)
  schema
end

private def constraint_tables(schema : CQL::Schema, deferrable : Symbol? = nil) : Nil
  schema.table :cst_rooms do
    primary :id, Int64
  end
  schema.table :cst_bookings do
    primary :id, Int64
    column :room_id, Int64
    integer :seats
    foreign_key :room_id, references: :cst_rooms, deferrable: deferrable if deferrable
  end
end

private def constraint_alter(schema : CQL::Schema, &) : CQL::AlterTable
  alter_table = CQL::AlterTable.new(schema.tables[:cst_bookings], schema)
  with alter_table yield
  alter_table
end

private ADD_ROOM_KEY = "ALTER TABLE cst_bookings ADD CONSTRAINT fk_cst_bookings_room_id FOREIGN KEY (room_id) " \
                       "REFERENCES cst_rooms (id) ON DELETE NO ACTION ON UPDATE NO ACTION"

describe "constraint options" do
  describe "deferrable:" do
    it "follows a foreign key in CREATE TABLE on PostgreSQL and SQLite" do
      postgres = constraint_schema(CQL::Adapter::Postgres, :cst_create_pg, :deferred)
      postgres.cst_bookings.create_sql.should contain("FOREIGN KEY (room_id) REFERENCES cst_rooms (id) DEFERRABLE INITIALLY DEFERRED")

      sqlite = constraint_schema(CQL::Adapter::SQLite, :cst_create_sqlite, :immediate)
      sqlite.cst_bookings.create_sql.should contain("ON UPDATE NO ACTION DEFERRABLE INITIALLY IMMEDIATE)")

      plain = constraint_schema(CQL::Adapter::Postgres, :cst_create_plain)
      plain.cst_bookings.foreign_key :room_id, references: :cst_rooms
      plain.cst_bookings.create_sql.should_not contain("DEFERRABLE")
    end

    it "is taken by references, which names the key" do
      schema = CQL::Schema.new(:cst_references, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
      schema.table(:cst_rooms) { primary :id, Int64 }
      schema.table :cst_seats do
        primary :id, Int64
        references :room, to: :cst_rooms, deferrable: :deferred
      end
      schema.cst_seats.create_sql.should contain(
        "CONSTRAINT fk_cst_seats_room_id FOREIGN KEY (room_id) REFERENCES cst_rooms (id) DEFERRABLE INITIALLY DEFERRED")
      schema.cst_seats.foreign_keys.first.deferrable.should eq(:deferred)
    end

    it "follows add_foreign_key and add_reference on PostgreSQL, and comes back with the inverse of a removal" do
      schema = constraint_schema(CQL::Adapter::Postgres, :cst_alter_pg)
      generator = schema.new_generator
      added = constraint_alter(schema) { add_foreign_key :room_id, references: :cst_rooms, deferrable: :immediate }
      added.statements(generator).should eq(["#{ADD_ROOM_KEY} DEFERRABLE INITIALLY IMMEDIATE"])
      added.inverse_statements(generator).should eq(["ALTER TABLE cst_bookings DROP CONSTRAINT fk_cst_bookings_room_id"])

      removed = constraint_alter(schema) { remove_foreign_key columns: :room_id, references: :cst_rooms, deferrable: :deferred }
      removed.inverse_statements(generator).should eq(["#{ADD_ROOM_KEY} DEFERRABLE INITIALLY DEFERRED"])

      reference = constraint_alter(schema) { add_reference :owner, to: :cst_rooms, index: false, deferrable: :deferred }
      reference.statements(generator).last.should end_with("ON UPDATE NO ACTION DEFERRABLE INITIALLY DEFERRED")
    end

    it "is refused on MySQL and CockroachDB, which check a key at each statement" do
      mysql = constraint_schema(CQL::Adapter::MySql, :cst_create_mysql, :deferred)
      error = expect_raises(CQL::MySqlUnsupportedFeatureError) { mysql.cst_bookings.create_sql }
      error.message.to_s.should contain("deferrable foreign keys")

      cockroach = constraint_schema(CQL::Adapter::CockroachDB, :cst_create_crdb, :deferred)
      error = expect_raises(CQL::DialectError) { cockroach.cst_bookings.create_sql }
      error.message.to_s.should contain("CockroachDB does not support deferrable foreign keys")

      plain = constraint_schema(CQL::Adapter::MySql, :cst_alter_mysql)
      alter_table = constraint_alter(plain) { add_foreign_key :room_id, references: :cst_rooms, deferrable: :deferred }
      expect_raises(CQL::MySqlUnsupportedFeatureError) { alter_table.statements(plain.new_generator) }
    end

    it "stays on the key in a copy of the declaration" do
      schema = constraint_schema(CQL::Adapter::Postgres, :cst_copy, :deferred)
      copy = schema.cst_bookings.copy_declaration(schema)
      copy.foreign_keys.map(&.deferrable).should eq([:deferred])
      copy.create_sql.should contain("DEFERRABLE INITIALLY DEFERRED")
    end

    it "is refused on a reference without a foreign key" do
      schema = constraint_schema(CQL::Adapter::Postgres, :cst_no_key)
      message = "deferrable: applies to the foreign key, and foreign_key: false declares none"
      expect_raises(ArgumentError, message) do
        schema.table(:cst_loose) { references :room, to: :cst_rooms, foreign_key: false, deferrable: :deferred }
      end
      expect_raises(ArgumentError, message) do
        constraint_alter(schema) { add_reference :owner, to: :cst_rooms, foreign_key: false, deferrable: :deferred }
      end
      expect_raises(ArgumentError, message) do
        constraint_alter(schema) { remove_reference :owner, to: :cst_rooms, foreign_key: false, deferrable: :deferred }
      end
    end

    it "takes :immediate or :deferred only" do
      schema = constraint_schema(CQL::Adapter::Postgres, :cst_modes)
      error = expect_raises(ArgumentError) { schema.cst_bookings.foreign_key :room_id, references: :cst_rooms, deferrable: :later }
      error.message.to_s.should contain("deferrable: takes :immediate or :deferred, not :later")
    end
  end

  describe "validate: false" do
    it "adds a foreign key or a check NOT VALID on PostgreSQL and CockroachDB, after a deferrable clause" do
      {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB}.each do |adapter|
        schema = constraint_schema(adapter, adapter.postgres? ? :cst_valid_pg : :cst_valid_crdb)
        alter_table = constraint_alter(schema) do
          add_foreign_key :room_id, references: :cst_rooms, validate: false
          add_check "seats > 0", name: :seats_positive, validate: false
          add_check "seats < 99", name: :seats_small
        end
        alter_table.statements(schema.new_generator).should eq([
          "#{ADD_ROOM_KEY} NOT VALID",
          "ALTER TABLE cst_bookings ADD CONSTRAINT seats_positive CHECK (seats > 0) NOT VALID",
          "ALTER TABLE cst_bookings ADD CONSTRAINT seats_small CHECK (seats < 99)",
        ])
        schema.cst_bookings.check_constraints.map(&.name).should eq(["seats_positive", "seats_small"])
      end

      postgres = constraint_schema(CQL::Adapter::Postgres, :cst_valid_deferred)
      both = constraint_alter(postgres) { add_foreign_key :room_id, references: :cst_rooms, deferrable: :deferred, validate: false }
      both.statements(postgres.new_generator).should eq(["#{ADD_ROOM_KEY} DEFERRABLE INITIALLY DEFERRED NOT VALID"])
    end

    it "is refused on MySQL and SQLite" do
      mysql = constraint_schema(CQL::Adapter::MySql, :cst_valid_mysql)
      alter_table = constraint_alter(mysql) { add_foreign_key :room_id, references: :cst_rooms, validate: false }
      error = expect_raises(CQL::MySqlUnsupportedFeatureError) { alter_table.statements(mysql.new_generator) }
      error.message.to_s.should contain("validate: false")

      sqlite = constraint_schema(CQL::Adapter::SQLite, :cst_valid_sqlite)
      alter_table = constraint_alter(sqlite) { add_check "seats > 0", validate: false }
      expect_raises(CQL::SQLiteUnsupportedFeatureError) { alter_table.statements(sqlite.new_generator) }
    end
  end

  describe "validate_foreign_key and validate_check" do
    it "validate the constraint by its name, its columns or its condition" do
      {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB}.each do |adapter|
        schema = constraint_schema(adapter, adapter.postgres? ? :cst_validate_pg : :cst_validate_crdb)
        generator = schema.new_generator
        alter_table = constraint_alter(schema) do
          validate_foreign_key :bookings_room
          validate_foreign_key columns: :room_id
          validate_foreign_key columns: [:room_id, :seats]
          validate_check name: :seats_positive
          validate_check "seats > 0"
        end
        statements = alter_table.statements(generator)
        statements[0..3].should eq([
          "ALTER TABLE cst_bookings VALIDATE CONSTRAINT bookings_room",
          "ALTER TABLE cst_bookings VALIDATE CONSTRAINT fk_cst_bookings_room_id",
          "ALTER TABLE cst_bookings VALIDATE CONSTRAINT fk_cst_bookings_room_id_seats",
          "ALTER TABLE cst_bookings VALIDATE CONSTRAINT seats_positive",
        ])
        named = constraint_alter(schema) { add_check "seats > 0" }.statements(generator).first
        statements[4].should eq("ALTER TABLE cst_bookings VALIDATE CONSTRAINT #{named.split[5]}")
      end
    end

    it "have nothing to undo" do
      schema = constraint_schema(CQL::Adapter::Postgres, :cst_validate_inverse)
      alter_table = constraint_alter(schema) do
        add_check "seats > 0", name: :seats_positive, validate: false
        validate_check name: :seats_positive
      end
      alter_table.inverse_statements(schema.new_generator).should eq(["ALTER TABLE cst_bookings DROP CONSTRAINT seats_positive"])
    end

    it "are refused on MySQL and SQLite, and for a name that is not an identifier" do
      mysql = constraint_schema(CQL::Adapter::MySql, :cst_validate_mysql)
      expect_raises(CQL::MySqlUnsupportedFeatureError) do
        constraint_alter(mysql) { validate_foreign_key columns: :room_id }.statements(mysql.new_generator)
      end
      sqlite = constraint_schema(CQL::Adapter::SQLite, :cst_validate_sqlite)
      expect_raises(CQL::SQLiteUnsupportedFeatureError) do
        constraint_alter(sqlite) { validate_check name: :seats_positive }.statements(sqlite.new_generator)
      end
      postgres = constraint_schema(CQL::Adapter::Postgres, :cst_validate_name)
      expect_raises(Exception, /seats; DROP TABLE cst_rooms/) do
        constraint_alter(postgres) { validate_check name: "seats; DROP TABLE cst_rooms" }.statements(postgres.new_generator)
      end
    end
  end

  describe "add_exclusion and remove_exclusion" do
    it "add and drop the constraint on PostgreSQL, under a given or a derived name" do
      schema = constraint_schema(CQL::Adapter::Postgres, :cst_exclusion_pg)
      generator = schema.new_generator
      definition = "USING gist (room_id WITH =, during WITH &&)"
      named = constraint_alter(schema) { add_exclusion definition, name: :no_double_booking }
      named.statements(generator).should eq(["ALTER TABLE cst_bookings ADD CONSTRAINT no_double_booking EXCLUDE #{definition}"])
      named.inverse_statements(generator).should eq(["ALTER TABLE cst_bookings DROP CONSTRAINT no_double_booking"])

      derived = constraint_alter(schema) { add_exclusion definition }.statements(generator).first
      derived.should match(/\AALTER TABLE cst_bookings ADD CONSTRAINT excl_cst_bookings_[0-9a-f]{8} EXCLUDE USING gist/)
      removed = constraint_alter(schema) { remove_exclusion definition }
      removed.statements(generator).should eq(["ALTER TABLE cst_bookings DROP CONSTRAINT #{derived.split[5]}"])
      removed.inverse_statements(generator).should eq([derived])
    end

    it "cannot be reversed when only the name is given" do
      schema = constraint_schema(CQL::Adapter::Postgres, :cst_exclusion_inverse)
      alter_table = constraint_alter(schema) { remove_exclusion name: :no_double_booking }
      alter_table.statements(schema.new_generator).should eq(["ALTER TABLE cst_bookings DROP CONSTRAINT no_double_booking"])
      error = expect_raises(CQL::IrreversibleMigration) { alter_table.inverse_statements(schema.new_generator) }
      error.message.to_s.should contain("remove_exclusion name: :no_double_booking")
      error.message.to_s.should contain("its definition")
    end

    it "is refused on CockroachDB, MySQL and SQLite" do
      cockroach = constraint_schema(CQL::Adapter::CockroachDB, :cst_exclusion_crdb)
      error = expect_raises(CQL::DialectError) do
        constraint_alter(cockroach) { add_exclusion "USING btree (room_id WITH =)" }.statements(cockroach.new_generator)
      end
      error.message.to_s.should contain("CockroachDB does not support exclusion constraints")
      expect_raises(CQL::DialectError, "CockroachDB does not support exclusion constraints") do
        constraint_alter(cockroach) { remove_exclusion name: :no_double_booking }.statements(cockroach.new_generator)
      end
      constraint_alter(cockroach) { remove_check name: :seats_positive }.statements(cockroach.new_generator)
        .should eq(["ALTER TABLE cst_bookings DROP CONSTRAINT seats_positive"])

      mysql = constraint_schema(CQL::Adapter::MySql, :cst_exclusion_mysql)
      expect_raises(CQL::MySqlUnsupportedFeatureError) do
        constraint_alter(mysql) { add_exclusion "USING btree (room_id WITH =)" }.statements(mysql.new_generator)
      end
      expect_raises(CQL::MySqlUnsupportedFeatureError) do
        constraint_alter(mysql) { remove_exclusion name: :no_double_booking }.statements(mysql.new_generator)
      end

      sqlite = constraint_schema(CQL::Adapter::SQLite, :cst_exclusion_sqlite)
      expect_raises(CQL::SQLiteUnsupportedFeatureError) do
        constraint_alter(sqlite) { add_exclusion "USING btree (room_id WITH =)" }.statements(sqlite.new_generator)
      end
    end

    it "refuses a name that is not an identifier" do
      schema = constraint_schema(CQL::Adapter::Postgres, :cst_exclusion_name)
      expect_raises(Exception, /bad name/) do
        constraint_alter(schema) { add_exclusion "USING btree (room_id WITH =)", name: "bad name" }.statements(schema.new_generator)
      end
    end
  end

  describe "read back from SQLite" do
    it "gives a foreign key no name: SQLite does not report one" do
      db_file = File.join(Dir.tempdir, "cql_constraint_options_#{Process.pid}_#{Random::Secure.hex(4)}.db")
      schema = CQL::Schema.new(:cst_sqlite_names, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
      begin
        constraint_tables(schema, :deferred)
        schema.cst_rooms.create!
        schema.cst_bookings.create!
        keys = schema.database.foreign_keys(:cst_bookings)
        keys.map(&.columns).should eq([["room_id"]])
        keys.map(&.name).should eq([nil])
        keys.map(&.deferrable).should eq([nil])
      ensure
        schema.close
        File.delete(db_file) if File.exists?(db_file)
      end
    end
  end

  describe "on a live PostgreSQL" do
    it "defers a key to commit, adds without validating, validates later, and excludes" do
      require_postgres!
      schema = CQL::Schema.new(:cst_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP TABLE IF EXISTS cst_bookings")
        schema.exec("DROP TABLE IF EXISTS cst_rooms")
        constraint_tables(schema)
        schema.cst_rooms.create!
        schema.cst_bookings.create!
        db = schema.database
        schema.exec("INSERT INTO cst_bookings (room_id, seats) VALUES (99, 0)")

        schema.alter :cst_bookings do
          add_foreign_key :room_id, references: :cst_rooms, deferrable: :deferred, validate: false
          add_check "seats > 0", name: :seats_positive, validate: false
        end
        key = db.foreign_keys(:cst_bookings).first
        {key.name, key.deferrable}.should eq({"fk_cst_bookings_room_id", "deferred"})
        db.checks(:cst_bookings).map(&.name).should eq(["seats_positive"])
        notes = db.table(:cst_bookings).notes
        notes.count(&.includes?("NOT VALID")).should eq(2)

        # The rows the table held break both constraints: validation finds them.
        expect_raises(Exception) { schema.alter(:cst_bookings) { validate_foreign_key columns: :room_id } }
        expect_raises(Exception) { schema.alter(:cst_bookings) { validate_check name: :seats_positive } }
        schema.exec("DELETE FROM cst_bookings")
        schema.alter :cst_bookings do
          validate_foreign_key columns: :room_id
          validate_check name: :seats_positive
        end
        db.table(:cst_bookings).notes.count(&.includes?("NOT VALID")).should eq(0)

        # Deferred: the booking may come before its room, as long as the room is there at commit.
        schema.transaction do
          schema.exec("INSERT INTO cst_bookings (room_id, seats) VALUES (1, 2)")
          schema.exec("INSERT INTO cst_rooms (id) OVERRIDING SYSTEM VALUE VALUES (1)")
        end
        expect_raises(Exception) do
          schema.transaction { schema.exec("INSERT INTO cst_bookings (room_id, seats) VALUES (2, 2)") }
        end

        content = CQL::SchemaDump.new(schema).generate_schema_content(:CstLive, :cst_live)
        content.should contain("foreign_key [:room_id], references: :cst_rooms, references_columns: [:id], deferrable: :deferred\n")

        schema.alter(:cst_bookings) { add_exclusion "USING btree (room_id WITH =)", name: :one_booking_per_room }
        expect_raises(Exception) { schema.exec("INSERT INTO cst_bookings (room_id, seats) VALUES (1, 3)") }
        db.table(:cst_bookings).notes.should contain(%(index "one_booking_per_room" is not dumped: it backs an exclusion constraint))
        schema.alter(:cst_bookings) { remove_exclusion name: :one_booking_per_room }
        schema.exec("INSERT INTO cst_bookings (room_id, seats) VALUES (1, 3)")
      ensure
        schema.exec("DROP TABLE IF EXISTS cst_bookings")
        schema.exec("DROP TABLE IF EXISTS cst_rooms")
        schema.close
      end
    end

    it "runs them from a migration and takes them back" do
      require_postgres!
      schema = CQL::Schema.new(:cst_migration_pg, postgres_database_url, CQL::Adapter::Postgres)
      original = CQL::Migrator.migrations
      begin
        schema.exec("DROP TABLE IF EXISTS cst_bookings")
        schema.exec("DROP TABLE IF EXISTS cst_rooms")
        schema.exec("DROP TABLE IF EXISTS cst_migrations")
        constraint_tables(schema)
        schema.cst_rooms.create!
        schema.cst_bookings.create!
        CQL::Migrator.migrations = [ConstraintSpecChange.as(CQL::BaseMigration.class)]
        migrator = CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :cst_migrations, auto_sync: false))
        db = schema.database

        migrator.up
        db.foreign_keys(:cst_bookings).map(&.deferrable).should eq(["deferred"])
        db.checks(:cst_bookings).size.should eq(1)
        db.table(:cst_bookings).notes.should eq([%(index "one_booking_per_room" is not dumped: it backs an exclusion constraint)])

        migrator.rollback
        db.foreign_keys(:cst_bookings).should be_empty
        db.checks(:cst_bookings).should be_empty
        db.table(:cst_bookings).notes.should be_empty
      ensure
        CQL::Migrator.migrations = original
        schema.exec("DROP TABLE IF EXISTS cst_bookings")
        schema.exec("DROP TABLE IF EXISTS cst_rooms")
        schema.exec("DROP TABLE IF EXISTS cst_migrations")
        schema.close
      end
    end
  end
end
