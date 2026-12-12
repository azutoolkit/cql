require "../../spec_helper"

describe "CQL compile-time safety" do
  it "raises a clear error for unsupported validation predicates" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class BrokenValidation
        include CQL::ActiveRecord::Validations

        property name : String?

        validate :name, typo: true
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL validation error")
    error.should contain("unsupported predicate `typo`")
  end

  it "raises a clear error for an on: context that is not a symbol" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class BrokenContext
        include CQL::ActiveRecord::Validations

        property name : String?

        validate :name, presence: true, on: "create"
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL validation error in BrokenContext: `on:` for `:name` must be a symbol")
  end

  it "raises a clear error for malformed belongs_to declarations" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class BrokenBelongsTo
        include CQL::ActiveRecord::Model(Int32)

        property user_id : Int32?

        belongs_to "user", MissingUser, :user_id
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL belongs_to error")
    error.should contain("association name must be a symbol literal")
  end

  it "raises a clear error for unsupported has_many dependent options" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class BrokenHasMany
        include CQL::ActiveRecord::Model(Int32)

        has_many :posts, MissingPost, dependent: :explode
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL has_many error")
    error.should contain("unsupported dependent option `:explode`")
  end

  it "raises a clear error for unsupported has_one dependent options" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class BrokenHasOne
        include CQL::ActiveRecord::Model(Int32)

        has_one :profile, MissingProfile, dependent: :delete_all
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL has_one error")
    error.should contain("unsupported dependent option `:delete_all`")
  end

  it "raises a clear error for unsupported many_to_many dependent options" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class BrokenManyToMany
        include CQL::ActiveRecord::Model(Int32)

        many_to_many :tags, MissingTag, join_through: :missing_tags, dependent: :restrict_with_error
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL many_to_many error")
    error.should contain("unsupported dependent option `:restrict_with_error`")
  end

  it "says the belongs_to key was derived when the model has no such property, and how to name another" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class DerivedKeyAuthor
        include CQL::ActiveRecord::Model(Int64)
      end

      class DerivedKeyBook
        include CQL::ActiveRecord::Model(Int64)

        property writer_id : Int64?

        belongs_to :author, DerivedKeyAuthor
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL belongs_to error in DerivedKeyBook: foreign key `:author_id`, derived from the association name, is not defined")
    error.should contain("belongs_to :author, DerivedKeyAuthor, :your_key")
  end

  it "says the same when the belongs_to target is defined after the model" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class LateKeyBook
        include CQL::ActiveRecord::Model(Int64)

        belongs_to :author, LateKeyAuthor
      end

      class LateKeyAuthor
        include CQL::ActiveRecord::Model(Int64)
      end
      CRYSTAL

    success.should be_false
    error.should contain("foreign key `:author_id`, derived from the association name, is not defined")
    error.should contain("belongs_to :author, LateKeyAuthor, :your_key")
  end

  it "raises a clear error when belongs_to foreign key type does not match target primary key type" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class MismatchedUser
        include CQL::ActiveRecord::Model(Int64)
      end

      class MismatchedPost
        include CQL::ActiveRecord::Model(Int32)

        property user_id : Int32?

        belongs_to :user, MismatchedUser, :user_id
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL belongs_to error")
    error.should contain("foreign key `:user_id` type Int32 does not match MismatchedUser.id! primary key type Int64")
  end

  it "raises a clear error when a later-defined belongs_to target has a mismatched primary key type" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class ForwardPost
        include CQL::ActiveRecord::Model(Int32)

        property user_id : Int32?

        belongs_to :user, ForwardUser, :user_id
      end

      class ForwardUser
        include CQL::ActiveRecord::Model(Int64)
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL belongs_to error")
    error.should contain("foreign key `:user_id` type Int32 does not match ForwardUser.id! primary key type Int64")
  end

  it "raises a clear error when has_many target foreign key type does not match parent primary key type" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class MismatchedComment
        include CQL::ActiveRecord::Model(Int32)

        property post_id : Int32?
      end

      class MismatchedPost
        include CQL::ActiveRecord::Model(Int64)

        has_many :comments, MismatchedComment, foreign_key: :post_id
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL has_many error")
    error.should contain("target foreign key MismatchedComment#post_id type Int32 does not match MismatchedPost.id! primary key type Int64")
  end

  it "raises a clear error when a later-defined has_many target has a mismatched foreign key type" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class ForwardPost
        include CQL::ActiveRecord::Model(Int64)

        has_many :comments, ForwardComment, foreign_key: :post_id
      end

      class ForwardComment
        include CQL::ActiveRecord::Model(Int32)

        property post_id : Int32?
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL has_many error")
    error.should contain("target foreign key ForwardComment#post_id type Int32 does not match ForwardPost.id! primary key type Int64")
  end

  it "raises a clear error when a has_many foreign key is the target's primary key" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      SharedKeyDB = CQL::Schema.define(:shared_key_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3:///tmp/shared_key_spec.db") do
        table :passports do
          primary :shelf_no, Int32
        end
      end

      class SharedPassport
        include CQL::ActiveRecord::Model(Int32)
        db_context SharedKeyDB, :passports, primary_key: :shelf_no

        def initialize
        end
      end

      class SharedShelf
        include CQL::ActiveRecord::Model(Int32)

        has_many :passports, SharedPassport, foreign_key: :shelf_no
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL has_many error in SharedShelf")
    error.should contain("foreign key `shelf_no` is the primary key of SharedPassport")
  end

  it "raises a clear error when a has_one foreign key is the target's primary key" do
    success, _output, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      class SharedProfile
        include CQL::ActiveRecord::Model(Int32)

        def initialize
        end
      end

      class SharedAccount
        include CQL::ActiveRecord::Model(Int32)

        has_one :profile, SharedProfile, foreign_key: :id
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL has_one error in SharedAccount")
    error.should contain("foreign key `id` is the primary key of SharedProfile")
  end

  it "raises a clear schema mapping error when model getter type does not match schema column type" do
    db_path = File.join(Dir.tempdir, "cql_broken_schema_#{Random.rand(1_000_000)}.db")
    success, _output, error = Snippets.run <<-CRYSTAL
      require "sqlite3"
      require "./src/cql"

      ENV["CQL_VALIDATE_SCHEMA_MAPPINGS"] = "1"

      BrokenSchema = CQL::Schema.define(
        :broken_schema,
        "sqlite3://#{db_path}",
        CQL::Adapter::SQLite
      ) do
        table :broken_users do
          primary :id, Int32
          column :name, String
        end
      end

      class BrokenUser
        include CQL::ActiveRecord::Model(Int32)

        db_context BrokenSchema, :broken_users

        property name : Int32
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL schema mapping error")
    error.should contain("schema column `broken_users.name` type String does not match model getter `name` type Int32")
  ensure
    File.delete(db_path) if db_path && File.exists?(db_path)
  end

  it "validates schema mappings of models without db_context" do
    db_path = File.join(Dir.tempdir, "cql_inferred_schema_#{Random.rand(1_000_000)}.db")
    success, _output, error = Snippets.run <<-CRYSTAL
      require "sqlite3"
      require "./src/cql"

      ENV["CQL_VALIDATE_SCHEMA_MAPPINGS"] = "1"

      InferredBrokenSchema = CQL::Schema.define(
        :inferred_broken_schema,
        "sqlite3://#{db_path}",
        CQL::Adapter::SQLite
      ) do
        table :inferred_broken_users do
          primary :id, Int32
          column :name, String
        end
      end

      class InferredOrphanRecord
        include CQL::ActiveRecord::Model(Int32)

        property name : String
      end

      class InferredBrokenUser
        include CQL::ActiveRecord::Model(Int32)

        property name : Int32
      end
      CRYSTAL

    success.should be_false
    error.should contain("CQL schema mapping error")
    error.should contain("schema column `inferred_broken_users.name` type String does not match model getter `name` type Int32")
    error.should_not contain("no `CQL::Schema.define` block declares")
  ensure
    File.delete(db_path) if db_path && File.exists?(db_path)
  end

  it "validates the primary key of a model without db_context" do
    db_path = File.join(Dir.tempdir, "cql_inferred_key_#{Random.rand(1_000_000)}.db")
    success, _output, error = Snippets.run <<-CRYSTAL
      require "sqlite3"
      require "./src/cql"

      ENV["CQL_VALIDATE_SCHEMA_MAPPINGS"] = "1"

      InferredKeySchema = CQL::Schema.define(
        :inferred_key_schema,
        "sqlite3://#{db_path}",
        CQL::Adapter::SQLite
      ) do
        table :inferred_keyed_things do
          primary :thing_no, Int32
          column :name, String
        end
      end

      class InferredKeyedThing
        include CQL::ActiveRecord::Model(Int32)

        property name : String
      end
      CRYSTAL

    success.should be_false
    error.should contain("table `inferred_keyed_things` declares primary key `thing_no`, but the model maps `id` to `id`")
    error.should contain("primary_key: :thing_no")
  ensure
    File.delete(db_path) if db_path && File.exists?(db_path)
  end
end
