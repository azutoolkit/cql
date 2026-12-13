require "../spec_helper"

# A constraint violation raises one of CQL's names (`RecordNotUnique`, `InvalidForeignKey`, `NotNullViolation`,
# `CheckViolation`, all `StatementInvalid`) whatever the driver, with the driver's error as `cause`.

ConstraintErrorsDB = CQL::Schema.define(:constraint_errors, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("constraint_errors.db") + "?foreign_keys=true") do
  table :ce_owners do
    primary :id, Int64
    text :email
    index :email, unique: true
  end

  table :ce_items do
    primary :id, Int64
    bigint :owner_id
    text :name
    integer :quantity
    foreign_key [:owner_id], references: :ce_owners, references_columns: [:id]
    check "quantity > 0", name: :chk_ce_items_quantity
  end
end

class ConstraintErrorsOwner
  include CQL::ActiveRecord::Model(Int64)
  db_context ConstraintErrorsDB, :ce_owners

  property email : String

  def initialize(@email : String)
  end
end

private def violation(&) : Exception
  yield
  raise "expected a constraint violation"
rescue ex : CQL::StatementInvalid
  ex.as(Exception)
end

describe "constraint violations" do
  before_each do
    ConstraintErrorsDB.ce_owners.create!
    ConstraintErrorsDB.ce_items.create!
    ConstraintErrorsDB.insert.into(:ce_owners).values(id: 1_i64, email: "a@example.com").commit
  end

  after_each do
    ConstraintErrorsDB.ce_items.drop!
    ConstraintErrorsDB.ce_owners.drop!
  end

  describe "on SQLite" do
    it "raises RecordNotUnique for a duplicate, naming the table and columns" do
      error = violation { ConstraintErrorsDB.insert.into(:ce_owners).values(id: 2_i64, email: "a@example.com").commit }

      error.should be_a(CQL::RecordNotUnique)
      error.should be_a(CQL::ConstraintError)
      error = error.as(CQL::ConstraintError)
      error.table.should eq("ce_owners")
      error.columns.should eq(["email"])
      error.cause.should be_a(SQLite3::Exception)
    end

    it "raises RecordNotUnique for a duplicate primary key, from update and from a model" do
      ConstraintErrorsDB.insert.into(:ce_owners).values(id: 2_i64, email: "b@example.com").commit

      violation { ConstraintErrorsDB.update.table(:ce_owners).set(email: "a@example.com").where { ce_owners.id == 2_i64 }.commit }
        .should be_a(CQL::RecordNotUnique)
      violation { ConstraintErrorsOwner.new("a@example.com").save! }.should be_a(CQL::RecordNotUnique)
    end

    it "raises InvalidForeignKey, NotNullViolation and CheckViolation" do
      violation { ConstraintErrorsDB.insert.into(:ce_items).values(id: 1_i64, owner_id: 9_i64, name: "x", quantity: 1).commit }
        .should be_a(CQL::InvalidForeignKey)

      not_null = violation { ConstraintErrorsDB.exec("INSERT INTO ce_items (id, owner_id, quantity) VALUES (1, 1, 1)") }
      not_null.should be_a(CQL::NotNullViolation)
      not_null.as(CQL::ConstraintError).columns.should eq(["name"])

      check = violation { ConstraintErrorsDB.insert.into(:ce_items).values(id: 1_i64, owner_id: 1_i64, name: "x", quantity: 0).commit }
      check.should be_a(CQL::CheckViolation)
      check.as(CQL::ConstraintError).constraint.should eq("chk_ce_items_quantity")
    end

    it "leaves other errors alone" do
      error = expect_raises(SQLite3::Exception) { ConstraintErrorsDB.exec("INSERT INTO nowhere VALUES (1)") }
      error.should_not be_a(CQL::StatementInvalid)
    end

    it "keeps the error inside a transaction rescuable by name" do
      rescued = false
      ConstraintErrorsDB.transaction do
        ConstraintErrorsDB.insert.into(:ce_owners).values(id: 2_i64, email: "a@example.com").commit
      rescue CQL::RecordNotUnique
        rescued = true
      end
      rescued.should be_true
    end
  end

  describe "the dialects' translation" do
    it "reads SQLite's messages" do
      dialect = CQL::Adapter::SQLite.dialect
      dialect.constraint_error(Exception.new("UNIQUE constraint failed: users.a, users.b")).should be_nil # not the driver's error

      {
        "UNIQUE constraint failed: users.a, users.b" => {CQL::ConstraintError::Kind::Unique, "users", ["a", "b"], nil},
        "NOT NULL constraint failed: users.name"     => {CQL::ConstraintError::Kind::NotNull, "users", ["name"], nil},
        "FOREIGN KEY constraint failed"              => {CQL::ConstraintError::Kind::ForeignKey, nil, [] of String, nil},
        "CHECK constraint failed: chk_age"           => {CQL::ConstraintError::Kind::Check, nil, [] of String, "chk_age"},
      }.each do |message, (kind, table, columns, constraint)|
        error = dialect.constraint_error(SpecSQLiteError.new(message)).not_nil!.as(CQL::ConstraintError)
        error.kind.should eq(kind)
        error.table.should eq(table)
        error.columns.should eq(columns)
        error.constraint.should eq(constraint)
        error.message.should eq(message)
      end
      dialect.constraint_error(SpecSQLiteError.new("no such table: users")).should be_nil
    end

    it "reads MySQL's messages, which come as a bare Exception" do
      dialect = CQL::Adapter::MySql.dialect
      {
        "Duplicate entry 'a@b' for key 'users.idx_users_email'"                                                                                                              => {CQL::ConstraintError::Kind::Unique, "users", "idx_users_email", [] of String},
        "Cannot add or update a child row: a foreign key constraint fails (`app`.`posts`, CONSTRAINT `fk_posts_user` FOREIGN KEY (`user_id`) REFERENCES `users` (`id`))"     => {CQL::ConstraintError::Kind::ForeignKey, "posts", "fk_posts_user", [] of String},
        "Cannot delete or update a parent row: a foreign key constraint fails (`app`.`posts`, CONSTRAINT `fk_posts_user` FOREIGN KEY (`user_id`) REFERENCES `users` (`id`))" => {CQL::ConstraintError::Kind::ForeignKey, "posts", "fk_posts_user", [] of String},
        "Field 'name' doesn't have a default value"                                                                                                                          => {CQL::ConstraintError::Kind::NotNull, nil, nil, ["name"]},
        "Column 'name' cannot be null"                                                                                                                                       => {CQL::ConstraintError::Kind::NotNull, nil, nil, ["name"]},
        "Check constraint 'chk_age' is violated."                                                                                                                            => {CQL::ConstraintError::Kind::Check, nil, "chk_age", [] of String},
      }.each do |message, (kind, table, constraint, columns)|
        error = dialect.constraint_error(Exception.new(message)).not_nil!.as(CQL::ConstraintError)
        error.kind.should eq(kind)
        error.table.should eq(table)
        error.constraint.should eq(constraint)
        error.columns.should eq(columns)
      end
      dialect.constraint_error(Exception.new("Table 'app.users' doesn't exist")).should be_nil
      dialect.constraint_error(SpecSQLiteError.new("Duplicate entry 'x' for key 'k'")).should be_nil # another class
    end

    it "reads the pg shard's SQLSTATE, on PostgreSQL and CockroachDB" do
      [CQL::Adapter::Postgres, CQL::Adapter::CockroachDB].each do |adapter|
        {
          "23505" => CQL::ConstraintError::Kind::Unique, "23503" => CQL::ConstraintError::Kind::ForeignKey,
          "23502" => CQL::ConstraintError::Kind::NotNull, "23514" => CQL::ConstraintError::Kind::Check,
        }.each do |code, kind|
          error = adapter.dialect.constraint_error(spec_pq_error(code, "uq_users_email", "users")).not_nil!.as(CQL::ConstraintError)
          error.kind.should eq(kind)
          error.constraint.should eq("uq_users_email")
          error.table.should eq("users")
          error.cause.should be_a(PQ::PQError)
        end
        adapter.dialect.constraint_error(spec_pq_error("42P01", nil, nil)).should be_nil
      end
    end

    it "leaves the native engine's errors as they are, already carrying the names" do
      native = CQL::Postgres::ServerError.from({'C' => "23505", 'M' => "duplicate key", 'n' => "uq_users_email", 't' => "users"})
      native.should be_a(CQL::Postgres::UniqueViolation)
      native.should be_a(CQL::RecordNotUnique)
      native.as(CQL::StatementInvalid).constraint.should eq("uq_users_email")
      CQL::Adapter::Postgres.dialect.constraint_error(native).should be_nil

      CQL::Postgres::ServerError.from({'C' => "23503"}).should be_a(CQL::InvalidForeignKey)
      CQL::Postgres::ServerError.from({'C' => "23502"}).should be_a(CQL::NotNullViolation)
      CQL::Postgres::ServerError.from({'C' => "23514"}).should be_a(CQL::CheckViolation)
      CQL::Postgres::ServerError.from({'C' => "42P01"}).should_not be_a(CQL::StatementInvalid)
    end
  end
end

# An SQLite driver error with a chosen message (the driver's own needs a database handle).
class SpecSQLiteError < SQLite3::Exception
  def initialize(message : String)
    @code = 19
    @message = message
  end
end

private def spec_pq_error(code : String, constraint : String?, table : String?) : PQ::PQError
  fields = [PQ::Frame::ErrorResponse::Field.new(:code, code, 'C'.ord.to_u8)]
  fields << PQ::Frame::ErrorResponse::Field.new(:constraint_name, constraint, 'n'.ord.to_u8) if constraint
  fields << PQ::Frame::ErrorResponse::Field.new(:table_name, table, 't'.ord.to_u8) if table
  PQ::PQError.new(fields)
end
