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

  it "refuses a block that sets up a struct record, which would get a copy" do
    success, _, error = Snippets.compile <<-CRYSTAL
      require "./src/cql"

      BlockDB = CQL::Schema.define(:block_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://:memory:") do
        table :block_notes do
          primary :id, Int64, auto_increment: true
          text :body
        end
      end

      struct BlockNote
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: BlockDB, table: :block_notes

        property body : String = ""

        def initialize
        end
      end

      BlockNote.where(body: "x").first_or_initialize { |note| note.body = "y" }
      CRYSTAL

    success.should be_false
    error.should contain("CQL: BlockNote is a struct, so a block would set up a copy of the record")
  end

  describe "keyword keys" do
    preamble = <<-CRYSTAL
      require "./src/cql"

      KeyCheckDB = CQL::Schema.define(:key_check, adapter: CQL::Adapter::SQLite, uri: "sqlite3://:memory:") do
        table :key_authors do
          primary :id, Int64, auto_increment: true
          text :name
        end
        table :key_posts do
          primary :id, Int64, auto_increment: true
          bigint :author_id, null: true
          text :title
          integer :rank_no
          integer :views
        end
        table :key_badges do
          primary :id, UUID
          text :name
        end
      end

      class KeyAuthor
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: KeyCheckDB, table: :key_authors

        property name : String = ""
        has_many :posts, KeyPost, foreign_key: :author_id

        def initialize
        end
      end

      class KeyPost
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: KeyCheckDB, table: :key_posts

        property author_id : Int64?
        property title : String = ""
        @[DB::Field(key: "rank_no")]
        property rank : Int32 = 0
        property views : Int32 = 0
        @[DB::Field(ignore: true)]
        property title_confirmation : String? = nil
        belongs_to :author, KeyAuthor, :author_id

        def initialize
        end
      end

      class KeyBadge
        include CQL::ActiveRecord::Model(UUID)
        db_context schema: KeyCheckDB, table: :key_badges

        property name : String = ""

        def initialize
        end
      end
      CRYSTAL

    it "accepts the model's columns, column keys, id, qualified keys and, in writes, its virtual attributes" do
      success, _, error = Snippets.compile(preamble + "\n" + <<-CRYSTAL)
        KeyPost.where(title: "a", rank_no: 1, id: 1_i64, "key_authors.name": "b").where.not(views: 3).exists?(title: "a")
        KeyPost.find_by(title: "a")
        KeyPost.query.rewhere(title: "b").update_all(views: 1)
        KeyPost.query.update_counters(views: 1)
        KeyPost.create_with(title: "c").find_or_create_by(rank_no: 1)
        KeyPost.query.build(title: "d", title_confirmation: "d")
        KeyPost.create!(title: "e", title_confirmation: "e")
        KeyPost.new.update!(title: "f", title_confirmation: "f")
        KeyPost.update!(1_i64, title: "g")
        KeyPost.delete_by!(title: "h")
        KeyPost.where({:no_such_column => 1})
        KeyAuthor.new.posts.find_by(title: "i")
        KeyBadge.where(id: UUID.random, name: "j")
        CRYSTAL
      success.should be_true, error
    end

    stored = "Its columns: author_id, id, rank_no, title, views. Qualify a joined table's column"
    unjoined = "Its columns: author_id, id, rank_no, title, views. Use the Hash form"
    assignable = "Its columns: author_id, id, rank_no, title, title_confirmation, views. Declare it as a property"
    {
      "KeyPost.where(titel: 1)"                             => stored,
      "KeyPost.where.not(title_confirmation: 1)"            => stored,
      "KeyPost.find_by(titel: 1)"                           => stored,
      "KeyPost.find_by!(titel: 1)"                          => stored,
      "KeyPost.query.find_sole_by(titel: 1)"                => stored,
      "KeyPost.exists?(titel: 1)"                           => stored,
      "KeyPost.query.rewhere(titel: 1)"                     => stored,
      "KeyPost.query.update_all(titel: 1)"                  => unjoined,
      "KeyPost.query.update_counters(titel: 1)"             => unjoined,
      "KeyPost.query.find_or_initialize_by(titel: 1)"       => stored,
      "KeyPost.query.find_or_create_by(titel: 1)"           => stored,
      "KeyPost.query.create_or_find_by(titel: 1)"           => stored,
      "KeyPost.update!(1_i64, titel: 1)"                    => unjoined,
      "KeyPost.delete_by!(titel: 1)"                        => unjoined,
      "KeyAuthor.new.posts.find(titel: 1)"                  => stored,
      "KeyPost.on(KeyCheckDB.binding).delete_by!(titel: 1)" => unjoined,
      "KeyPost.create_with(titel: 1)"                       => assignable,
      "KeyPost.query.build(titel: 1)"                       => assignable,
      "KeyPost.create!(titel: 1)"                           => assignable,
      "KeyPost.new.update!(titel: 1)"                       => assignable,
      "KeyPost.on(KeyCheckDB.binding).create!(titel: 1)"    => assignable,
    }.each do |call, columns|
      it "rejects #{call} when compiled" do
        success, _, error = Snippets.compile(preamble + "\n" + call + "\n")
        success.should be_false
        key = call[/\((?:1_i64, )?(\w+):/, 1]
        error.should contain("CQL: #{call[/^\w+/] == "KeyAuthor" ? "KeyPost" : call[/^\w+/]} has no column `#{key}`. #{columns}")
      end
    end

    it "names a UUID model's columns, its key included" do
      success, _, error = Snippets.compile(preamble + "\nKeyBadge.where(nmae: 1)\n")
      success.should be_false
      error.should contain("CQL: KeyBadge has no column `nmae`. Its columns: id, name.")
    end

    # The association names of `joins`, `left_joins`, `preload` and `where.missing`/`associated` share the model above.
    describe "association names" do
      it "accepts declared names, nested keys, Strings and names on a bound model" do
        success, _, error = Snippets.compile(preamble + "\n" + <<-CRYSTAL)
          KeyAuthor.joins(:posts).left_joins(posts: :author).preload(:posts).to_sql
          KeyAuthor.query.joins(:posts) { posts.title == "a" }.where.missing(:posts).where.associated(:posts)
          KeyPost.joins(:author, author: :posts).left_joins(:author) { author.name == "b" }
          KeyAuthor.joins("posts").preload("posts").where.missing("posts")
          KeyAuthor.joins(KeyAuthor::Association::Posts)
          KeyAuthor.on(KeyCheckDB.binding).joins(:posts).preload(:posts)
          KeyAuthor.preload(posts: :author).preload("posts", posts: [:author]).to_sql
          KeyAuthor.on(KeyCheckDB.binding).preload(:posts, posts: {author: :posts})
          KeyAuthor.eager_load(:posts).to_sql
          KeyPost.query.eager_load("author").eager_load(:author, :author)
          KeyAuthor.on(KeyCheckDB.binding).eager_load(:posts)
          CRYSTAL
        success.should be_true, error
      end

      {
        "KeyAuthor.joins(:postz)"                        => "to match a member of enum KeyAuthor::Association",
        "KeyAuthor.query.left_joins(:postz) { id == 1 }" => "to match a member of enum KeyAuthor::Association",
        "KeyAuthor.preload(:postz)"                      => "to match a member of enum KeyAuthor::Association",
        "KeyAuthor.eager_load(:postz)"                   => "to match a member of enum KeyAuthor::Association",
        "KeyAuthor.query.where.missing(:postz)"          => "to match a member of enum KeyAuthor::Association",
        "KeyAuthor.query.where.associated(:postz)"       => "to match a member of enum KeyAuthor::Association",
        "KeyAuthor.joins(postz: :author)"                => "CQL: KeyAuthor has no association `postz`. Its associations: posts.",
        "KeyAuthor.preload(postz: :author)"              => "CQL: KeyAuthor has no association `postz`. Its associations: posts.",
        "KeyBadge.joins(:posts)"                         => "to match a member of enum KeyBadge::Association",
      }.each do |call, message|
        it "rejects #{call} when compiled" do
          success, _, error = Snippets.compile(preamble + "\n" + call + "\n")
          success.should be_false
          error.should contain(message)
        end
      end

      it "suggests the declared name for a typo" do
        success, _, error = Snippets.compile(preamble + "\nKeyAuthor.joins(:post)\n")
        success.should be_false
        error.should contain("Did you mean :posts?")
      end

      # Crystal finds no `T::Association` through a model that has subclasses, so its class methods check literal
      # names and its relations take Strings; a subclass's relations take literals.
      describe "on a model that has subclasses" do
        subclassed = preamble + "\nclass KeyGuestPost < KeyPost\nend\n"

        it "accepts literal names on its class methods, Strings on its relations and literals on a subclass's" do
          success, _, error = Snippets.compile(subclassed + <<-CRYSTAL)
            KeyPost.joins(:author).to_sql
            KeyPost.left_joins(:author) { author.name == "b" }.preload("author").to_sql
            KeyPost.preload(:author).to_sql
            KeyPost.eager_load(:author).order_by(title: :asc).to_sql
            KeyPost.query.preload("author").where.missing("author").select(:title)
            KeyPost.on(KeyCheckDB.binding).preload(:author)
            KeyPost.on(KeyCheckDB.binding).joins(:author)
            KeyGuestPost.query.joins(:author).preload(:author).where.missing(:author).order_by(title: :asc)
            CRYSTAL
          success.should be_true, error
        end

        it "rejects an undeclared literal name on its class methods" do
          success, _, error = Snippets.compile(subclassed + "\nKeyPost.preload(:authr)\n")
          success.should be_false
          error.should contain("to match a member of enum KeyPost::Association")
        end

        # Pins the Crystal limitation the String form works around (Crystal 1.22 says `undefined constant
        # T::Association`): it fails to compile, it does not misbehave. A compiler that lifts it fails this spec,
        # and the literal form can then be documented.
        it "does not compile a literal name on its relation" do
          success, _, _ = Snippets.compile(subclassed + "\nKeyPost.query.preload(:author)\n")
          success.should be_false
        end

        it "rejects another model's association member on a bound model" do
          success, _, error = Snippets.compile(subclassed + "\nKeyPost.on(KeyCheckDB.binding).joins(KeyAuthor::Association::Posts)\n")
          success.should be_false
          error.should contain("cql_association_name")
        end
      end
    end
  end
  describe "secure attributes" do
    preamble = <<-CRYSTAL
      require "./src/cql"

      SecureCheckDB = CQL::Schema.define(:secure_check, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./secure_check.db") do
        table :accounts do
          primary :id, Int64, auto_increment: true
          text :email
          text :password_digest
        end
      end

      class SecureCheckAccount
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: SecureCheckDB, table: :accounts

        property email : String = ""
        has_secure_password

        def initialize
        end
      end
      CRYSTAL

    it "compiles a model with a password and builds it" do
      success, _, error = Snippets.compile(preamble + "\nSecureCheckAccount.build { |record| record.password = \"x\" }.valid?\n")
      success.should be_true, error
    end

    it "refuses a password given to the class create!, which would drop it" do
      success, _, error = Snippets.compile(preamble + "\nSecureCheckAccount.create!(email: \"a\", password: \"x\")\n")
      success.should be_false
      error.should contain("SecureCheckAccount.create!(**fields) inserts columns directly, without callbacks, so `password`")
    end

    it "refuses a password given to a bound model's create!" do
      success, _, error = Snippets.compile(preamble + "\nSecureCheckAccount.on(SecureCheckDB.binding).create!(email: \"a\", password: \"x\")\n")
      success.should be_false
      error.should contain("inserts columns directly, without callbacks, so `password`")
    end

    it "refuses a token shorter than 24 characters" do
      success, _, error = Snippets.compile(preamble + "\nclass ShortToken\n  include CQL::ActiveRecord::Model(Int64)\n  db_context schema: SecureCheckDB, table: :accounts\n  has_secure_token :api_token, length: 12\nend\n")
      success.should be_false
      error.should contain("`length:` for `api_token` must be at least 24, got 12")
    end
  end
  describe "through associations" do
    preamble = <<-CRYSTAL
      require "./src/cql"

      ThroughCheckDB = CQL::Schema.define(:through_check, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./through_check.db") do
        table :posts do
          primary :id, Int64, auto_increment: true
        end
        table :taggings do
          primary :id, Int64, auto_increment: true
          bigint :post_id
          bigint :tag_id
        end
        table :tags do
          primary :id, Int64, auto_increment: true
        end
      end

      class CheckTag
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: ThroughCheckDB, table: :tags
      end

      class CheckTagging
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: ThroughCheckDB, table: :taggings
        property post_id : Int64 = 0_i64
        property tag_id : Int64 = 0_i64
        belongs_to :check_tag, CheckTag, :tag_id
      end
      CRYSTAL

    {
      "has_many :check_tags, CheckTag, through: :taggingz"                                                              => "goes through `taggingz`, but CheckPost declares no has_many, has_one or belongs_to association of that name",
      "has_many :labels, CheckTag, through: :check_taggings"                                                            => "which has no association named `label` or `labels`. Name it with `source:`",
      "has_many :labels, CheckTagging, through: :check_taggings, source: :check_tag"                                    => "`labels` is declared with CheckTagging, but its source `CheckTagging#check_tag` leads to CheckTag",
      "has_many :check_tags, CheckTag, through: :check_taggings, dependent: :destroy"                                   => "so it takes only `source:` besides the name and type",
      "has_one :check_tag, CheckTag, through: :check_taggings, cache: false"                                            => "so it takes only `source:` besides the name and type",
      "has_many :check_tags, CheckTag, foreign_key: :post_id, source: :check_tag"                                       => "names the source of a through association; add `through:` or remove it",
      "has_many :check_tags, CheckTag, through: :check_taggings\n  has_many :deep_tags, CheckTag, through: :check_tags" => "which is itself a through association",
    }.each do |declaration, message|
      it "rejects #{declaration}" do
        success, _, error = Snippets.compile(preamble + <<-CRYSTAL)

          class CheckPost
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: ThroughCheckDB, table: :posts
            has_many :check_taggings, CheckTagging, foreign_key: :post_id
            #{declaration}
          end
          CRYSTAL
        success.should be_false
        error.should contain(message)
      end
    end

    it "accepts writers on a through association over a join model" do
      success, _, error = Snippets.compile(preamble + <<-CRYSTAL)

        class CheckPost
          include CQL::ActiveRecord::Model(Int64)
          db_context schema: ThroughCheckDB, table: :posts
          has_many :check_taggings, CheckTagging, foreign_key: :post_id
          has_many :check_tags, CheckTag, through: :check_taggings
        end

        CheckPost.find!(1).add_check_tags(CheckTag.find!(1))
        CheckPost.find!(1).remove_check_tags(CheckTag.find!(1))
        CheckPost.find!(1).clear_check_tags
        CRYSTAL
      error.should eq ""
      success.should be_true
    end

    it "rejects writers on a through association over no join model" do
      success, _, error = Snippets.compile(preamble + <<-CRYSTAL)

        class CheckTag
          has_many :check_taggings, CheckTagging, foreign_key: :tag_id
        end

        class CheckTagging
          has_many :siblings, CheckTagging, through: :check_tag, source: :check_taggings
        end

        CheckTagging.find!(1).add_siblings(CheckTagging.find!(2))
        CRYSTAL
      success.should be_false
      error.should contain("`siblings` has no writers: they add and remove rows of a join model, so `check_tag` must be a has_many and its source `check_taggings` a belongs_to")
    end
  end

  describe "polymorphic associations" do
    preamble = <<-CRYSTAL
      require "./src/cql"

      PolyCheckDB = CQL::Schema.define(:poly_check, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./poly_check.db") do
        table :posts do
          primary :id, Int64, auto_increment: true
        end
        table :photos do
          primary :id, Int32, auto_increment: true
        end
        table :comments do
          primary :id, Int64, auto_increment: true
          bigint :commentable_id, null: true
          text :commentable_type, null: true
        end
      end

      class PolyPhoto
        include CQL::ActiveRecord::Model(Int32)
        db_context schema: PolyCheckDB, table: :photos
      end

      class PolyNote
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: PolyCheckDB, table: :posts
      end
      CRYSTAL

    comment = "property commentable_id : Int64?\n  property commentable_type : String?\n  "
    {
      {comment + "belongs_to :commentable, polymorphic: [PolyPost]", "has_many :comments, PolyComment, as: :commentablez"}                                                                                                                     => "`comments` is the other side of `commentablez`, but PolyComment declares no polymorphic belongs_to of that name",
      {comment + "belongs_to :commentable, polymorphic: [PolyNote]", "has_many :comments, PolyComment, as: :commentable"}                                                                                                                      => "reads PolyComment's polymorphic `commentable`, which does not list PolyPost",
      {comment + "belongs_to :commentable, polymorphic: [PolyPost], foreign_type: :kind", "has_many :comments, PolyComment, as: :commentable"}                                                                                                 => "polymorphic `commentable` needs `commentable_id` and `kind`",
      {comment + "belongs_to :commentable, polymorphic: [PolyPost, PolyPhoto]", ""}                                                                                                                                                            => "`commentable_id` of polymorphic `commentable` is Int64, but PolyPhoto's primary key is Int32",
      {"property commentable_id : Int64?\n  property commentable_type : Int32?\n  belongs_to :commentable, polymorphic: [PolyPost]", ""}                                                                                                       => "must be a String (nilable), not",
      {comment + "belongs_to :commentable, PolyPost, polymorphic: [PolyPost]", ""}                                                                                                                                                             => "is polymorphic, so it takes the models in `polymorphic:`",
      {comment + "belongs_to :commentable, polymorphic: PolyPost", ""}                                                                                                                                                                         => "lists the models it can belong to, for example `polymorphic: [Post, Photo]`",
      {comment + "belongs_to :commentable, PolyPost, foreign_type: :commentable_type", ""}                                                                                                                                                     => "names the type column of a polymorphic association; add `polymorphic: [...]`",
      {comment + "belongs_to :commentable, polymorphic: [PolyPost]", "has_many :comments, PolyComment, foreign_type: :commentable_type"}                                                                                                       => "names the type column of a polymorphic association; add `as:`",
      {comment + "belongs_to :commentable, polymorphic: [PolyPost]", "has_many :comments, PolyComment, as: :commentable, foreign_type: :kind"}                                                                                                 => "pass those as `foreign_key:` and `foreign_type:`",
      {comment + "belongs_to :commentable, polymorphic: [PolyPost]\n  has_one :post, PolyPost, through: :commentable", ""}                                                                                                                     => "goes through `commentable`, which is polymorphic",
      {comment + "belongs_to :commentable, polymorphic: [PolyPost]", "has_many :comments, PolyComment, as: :commentable\n  has_many :replies, PolyComment, through: :comments, source: :comments"}                                             => "goes through `comments`, the side of a polymorphic association (`as:`)",
      {comment + "belongs_to :commentable, polymorphic: [PolyPost]\n  belongs_to :post, PolyPost, :commentable_id\n  has_many :siblings, PolyComment, through: :post, source: :comments", "has_many :comments, PolyComment, as: :commentable"} => "the source `comments` of `siblings` is polymorphic",
    }.each do |(comment_body, post_body), message|
      it "rejects #{comment_body.split("\n").last} / #{post_body}" do
        success, _, error = Snippets.compile(preamble + <<-CRYSTAL)

          class PolyComment
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: PolyCheckDB, table: :comments
            #{comment_body}
          end

          class PolyPost
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: PolyCheckDB, table: :posts
            #{post_body}
          end
          CRYSTAL
        success.should be_false
        error.should contain(message)
      end
    end
  end

  describe "inverse_of" do
    preamble = <<-CRYSTAL
      require "./src/cql"

      InverseCheckDB = CQL::Schema.define(:inverse_check, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./inverse_check.db") do
        table :users do
          primary :id, Int64, auto_increment: true
        end
        table :posts do
          primary :id, Int64, auto_increment: true
          bigint :user_id, null: true
        end
      end

      class OtherUser
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: InverseCheckDB, table: :users
      end
      CRYSTAL

    {
      {"belongs_to :user, InvUser", "has_many :posts, InvPost, foreign_key: :user_id, inverse_of: :writer", "class"}                                                                                          => "`inverse_of: writer` for `posts` names no belongs_to of InvPost",
      {"belongs_to :other, OtherUser, :user_id", "has_many :posts, InvPost, foreign_key: :user_id, inverse_of: :other", "class"}                                                                              => "names InvPost's `other`, which does not lead back to InvUser",
      {"belongs_to :user, InvUser, cache: false", "has_many :posts, InvPost, foreign_key: :user_id, inverse_of: :user", "class"}                                                                              => "which keeps no record (`cache: false`)",
      {"belongs_to :user, InvUser", "has_many :posts, InvPost, foreign_key: :user_id, inverse_of: \"user\"", "class"}                                                                                         => "`inverse_of:` for `posts` names the target's belongs_to, such as :user, or is false",
      {"property other_id : Int64?; belongs_to :other, InvUser, :other_id", "has_many :posts, InvPost, foreign_key: :user_id, inverse_of: :other", "class"}                                                   => "names InvPost's `other`, whose key is not `posts`'s `user_id`",
      {"property owner_id : Int64?; property owner_type : String?; belongs_to :owner, polymorphic: [InvUser]; belongs_to :user, InvUser", "has_many :posts, InvPost, as: :owner, inverse_of: :user", "class"} => "but `posts` is `as: owner`, so its inverse is the polymorphic belongs_to `owner`",
      {"belongs_to :user, InvUser", "has_many :posts, InvPost, foreign_key: :user_id, inverse_of: :user", "struct"}                                                                                           => "InvUser is a struct, and a record would keep a copy of it that goes stale",
      {"belongs_to :user, InvUser", "has_one :post, InvPost, foreign_key: :user_id, inverse_of: :user", "class"}                                                                                              => "",
    }.each do |(post_body, user_body, owner_kind), message|
      it(message.empty? ? "accepts #{user_body}" : "rejects #{user_body} on a #{owner_kind} when InvPost has #{post_body}") do
        success, _, error = Snippets.compile(preamble + <<-CRYSTAL)

          class InvPost
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: InverseCheckDB, table: :posts
            property user_id : Int64?
            #{post_body}
          end

          #{owner_kind} InvUser
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: InverseCheckDB, table: :users
            #{user_body}
          end
          CRYSTAL
        if message.empty?
          success.should be_true
        else
          success.should be_false
          error.should contain(message)
        end
      end
    end
  end

  describe "counter_cache" do
    preamble = <<-CRYSTAL
      require "./src/cql"

      CounterCheckDB = CQL::Schema.define(:counter_check, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./counter_check.db") do
        table :posts do
          primary :id, Int64, auto_increment: true
          integer :cnt_comments_count, default: 0
        end
        table :comments do
          primary :id, Int64, auto_increment: true
          bigint :cnt_post_id, null: true
          text :cnt_post_type, null: true
        end
      end
      CRYSTAL

    {
      {"property cnt_comments_count : Int32 = 0", "CntComment", "belongs_to :cnt_post, CntPost, counter_cache: true"}                                                  => "",
      {"", "CntComment", "belongs_to :cnt_post, CntPost, counter_cache: true"}                                                                                         => "keeps its count in CntPost's `cnt_comments_count`, which CntPost must declare as a non-nil integer",
      {"property cnt_comments_count : Int32? = nil", "CntComment", "belongs_to :cnt_post, CntPost, counter_cache: true"}                                               => ", not Int32 | ::Nil",
      {"property cnt_comments_count : Int32 = 0", "CntComment", "belongs_to :cnt_post, CntPost, counter_cache: \"cnt_comments_count\""}                                => "`counter_cache:` for `cnt_post` is true or the parent's column",
      {"property cnt_comments_count : Int32 = 0", "CntPerson", "belongs_to :cnt_post, CntPost, counter_cache: true"}                                                   => "named after CntPerson, whose plural is not regular: name it, for example `counter_cache: :cnt_person_count`",
      {"property cnt_comments_count : Int32 = 0", "CntComment", "property cnt_post_type : String?; belongs_to :cnt_post, polymorphic: [CntPost], counter_cache: true"} => "is polymorphic",
    }.each do |(post_body, child, child_body), message|
      it(message.empty? ? "accepts #{child_body}" : "rejects #{child} #{child_body} when CntPost has #{post_body.empty? ? "no column" : post_body}") do
        success, _, error = Snippets.compile(preamble + <<-CRYSTAL)

          class CntPost
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: CounterCheckDB, table: :posts
            #{post_body}
          end

          class #{child}
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: CounterCheckDB, table: :comments
            property cnt_post_id : Int64?
            #{child_body}
          end
          CRYSTAL
        if message.empty?
          success.should be_true
        else
          success.should be_false
          error.should contain(message)
        end
      end
    end
  end

  describe "touch" do
    preamble = <<-CRYSTAL
      require "./src/cql"

      TouchCheckDB = CQL::Schema.define(:touch_check, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./touch_check.db") do
        table :posts do
          primary :id, Int64, auto_increment: true
          timestamp :updated_at, null: true
          integer :edits, default: 0
        end
        table :comments do
          primary :id, Int64, auto_increment: true
          bigint :tch_post_id, null: true
          text :tch_post_type, null: true
        end
      end
      CRYSTAL

    {
      {"property updated_at : Time?", "belongs_to :tch_post, TchPost, touch: true"}                                                  => "",
      {"property edited_at : Time = Time.utc", "belongs_to :tch_post, TchPost, touch: :edited_at"}                                   => "",
      {"", "belongs_to :tch_post, TchPost, touch: true"}                                                                             => "touches TchPost's `updated_at`, which TchPost must declare as a time",
      {"property edits : Int32 = 0", "belongs_to :tch_post, TchPost, touch: :edits"}                                                 => ", not Int32",
      {"property updated_at : Time?", "belongs_to :tch_post, TchPost, touch: \"updated_at\""}                                        => "`touch:` for `tch_post` is true or the parent's time column",
      {"property updated_at : Time?", "property tch_post_type : String?; belongs_to :tch_post, polymorphic: [TchPost], touch: true"} => "touches no parent",
    }.each do |(post_body, child_body), message|
      it(message.empty? ? "accepts #{child_body} when TchPost has #{post_body}" : "rejects #{child_body} when TchPost has #{post_body.empty? ? "no column" : post_body}") do
        success, _, error = Snippets.compile(preamble + <<-CRYSTAL)

          class TchPost
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: TouchCheckDB, table: :posts
            #{post_body}
          end

          class TchComment
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: TouchCheckDB, table: :comments
            property tch_post_id : Int64?
            #{child_body}
          end
          CRYSTAL
        if message.empty?
          success.should be_true
        else
          success.should be_false
          error.should contain(message)
        end
      end
    end
  end

  describe "autosave" do
    preamble = <<-CRYSTAL
      require "./src/cql"

      AutosaveCheckDB = CQL::Schema.define(:autosave_check, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./autosave_check.db") do
        table :parents do
          primary :id, Int64, auto_increment: true
        end
        table :children do
          primary :id, Int64, auto_increment: true
          bigint :asc_parent_id, null: true
          text :asc_parent_type, null: true
        end
      end

      class AscChild
        include CQL::ActiveRecord::Model(Int64)
        db_context schema: AutosaveCheckDB, table: :children
        property asc_parent_id : Int64?
        property asc_parent_type : String?
      end
      CRYSTAL

    {
      {"has_one :asc_child, AscChild, autosave: true", ""}                      => "",
      {"", "belongs_to :asc_parent, AscParent, autosave: true"}                 => "",
      {"has_one :asc_child, AscChild, autosave: :yes", ""}                      => "`autosave:` for `asc_child` is true or false",
      {"has_one :asc_child, AscChild, autosave: true, cache: false", ""}        => "needs `cache: true`",
      {"", "belongs_to :asc_parent, AscParent, autosave: true, cache: false"}   => "needs `cache: true`",
      {"", "belongs_to :asc_parent, polymorphic: [AscParent], autosave: true"}  => "does not autosave",
      {"has_many :asc_children, AscChild, autosave: true", ""}                  => "",
      {"has_many :asc_children, AscChild, autosave: :yes", ""}                  => "`autosave:` for `asc_children` is true or false",
      {"has_many :asc_children, AscChild, through: :links, autosave: true", ""} => "takes only `source:`",
    }.each do |(parent_body, child_body), message|
      it(message.empty? ? "accepts #{parent_body}#{child_body}" : "rejects #{parent_body}#{child_body}") do
        success, _, error = Snippets.compile(preamble + <<-CRYSTAL)

          class AscParent
            include CQL::ActiveRecord::Model(Int64)
            db_context schema: AutosaveCheckDB, table: :parents
            #{parent_body}
          end

          class AscChild
            #{child_body}
          end
          CRYSTAL
        if message.empty?
          success.should be_true
        else
          success.should be_false
          error.should contain(message)
        end
      end
    end
  end

  describe "a program that writes rows by key before it declares its first Int64 column" do
    # The empty schema is part of the case: a declared table would give the compiler the other column types first.
    {
      "a single key" => {
        "Int64", "db_context schema: LateKeyDB, table: :late_mails", "primary :id, Int64",
      },
      "a composite key" => {
        "{Int64, Int32}", "db_context schema: LateKeyDB, table: :late_mails, primary_key: [:box_id, :number]",
        "column :box_id, Int64; column :number, Int32; primary_key [:box_id, :number]",
      },
    }.each do |kind, (key_type, context, columns)|
      it "compiles with #{kind}" do
        success, _, error = Snippets.compile <<-CRYSTAL
          require "./src/cql"
          require "sqlite3"

          LateKeyDB = CQL::Schema.define(:late_key_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3::memory:") { }

          class LateMail
            include CQL::ActiveRecord::Model(#{key_type})
            #{context}
            property box_id : Int64 = 0_i64
            property number : Int32 = 0
          end

          LateMail.where(number: 1).delete_all

          class CreateLateMails < CQL::Migration(1)
            def change
              create_table(:late_mails) { #{columns} }
            end
          end
          CreateLateMails.new(LateKeyDB).change
          CRYSTAL
        error.should eq("")
        success.should be_true
      end
    end
  end
end
