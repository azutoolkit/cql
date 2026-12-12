require "../spec_helper"

abstract class RemoveReferenceSpecMigration < CQL::BaseMigration
  # SQLite neither adds nor drops a foreign key on an existing table.
  class_property? foreign_keys = false
end

class RemoveReferenceSpecCreate < RemoveReferenceSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :rr_posts do
      primary :id, Int64
    end
    create_table :rr_tags do
      primary :id, Int64
    end
    create_table :rr_comments do
      primary :id, Int64
      references :commentable, polymorphic: true
    end
    create_join_table :rr_posts, :rr_tags do
      text :note, null: true
    end
    change_table :rr_posts do
      add_reference :rr_tag, foreign_key: RemoveReferenceSpecMigration.foreign_keys?
      add_reference :subject, polymorphic: true
    end
  end
end

class RemoveReferenceSpecRemove < RemoveReferenceSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    remove_reference :rr_posts, :rr_tag, foreign_key: RemoveReferenceSpecMigration.foreign_keys?
    remove_reference :rr_posts, :subject, polymorphic: true
    drop_join_table :rr_posts, :rr_tags do
      text :note, null: true
    end
    remove_timestamps :rr_tags if RemoveReferenceSpecMigration.foreign_keys?
  end
end

private def remove_reference_schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
  schema = case adapter
           in .sq_lite?
             CQL::Schema.new(name, "sqlite3://%3Amemory%3A?initial_pool_size=0", adapter)
           in .my_sql?
             CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter,
               source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
           in .postgres?, .cockroach_db?
             CQL::Schema.new(name, "postgres://localhost:1/none?initial_pool_size=0", adapter)
           end
  schema.table :users do
    primary :id, Int64
  end
  schema.table :comments do
    primary :id, Int64
    references :user, on_delete: :cascade
    references :commentable, polymorphic: true
    timestamps
  end
  schema
end

private def with_remove_reference_migrator(*migrations : CQL::BaseMigration.class, &)
  original = CQL::Migrator.migrations
  db_file = File.join(Dir.tempdir, "cql_remove_reference_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:remove_reference_live, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    CQL::Migrator.migrations = migrations.to_a.map(&.as(CQL::BaseMigration.class))
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false)), schema
  ensure
    CQL::Migrator.migrations = original
    # The SQLite driver raises a failed statement's error once more when its connection closes.
    begin
      schema.close
    rescue SQLite3::Exception
    end
    File.delete(db_file) if File.exists?(db_file)
  end
end

private def remove_reference_block(alter_table : CQL::AlterTable, &)
  with alter_table yield
end

private def remove_reference_alter(adapter : CQL::Adapter, name : Symbol, &) : {Array(String), Array(String)}
  schema = remove_reference_schema(adapter, name)
  alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
  with alter_table yield
  {alter_table.statements(schema.new_generator), alter_table.inverse_statements(schema.new_generator)}
end

describe "remove_reference, remove_timestamps and drop_join_table" do
  describe "remove_reference" do
    it "drops the foreign key, the index and the column, and its inverse adds them back" do
      forward, inverse = remove_reference_alter(CQL::Adapter::Postgres, :remove_reference_pg) do
        remove_reference :user, on_delete: :cascade
      end
      forward.should eq([
        "ALTER TABLE comments DROP CONSTRAINT fk_comments_user_id",
        "DROP INDEX IF EXISTS idx_comments_user_id",
        "ALTER TABLE comments DROP COLUMN user_id",
      ])
      inverse.should eq([
        "ALTER TABLE comments ADD COLUMN user_id BIGINT",
        "CREATE INDEX idx_comments_user_id ON comments (user_id)",
        "ALTER TABLE comments ADD CONSTRAINT fk_comments_user_id FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE ON UPDATE NO ACTION",
      ])
    end

    it "is the inverse of add_reference, statement for statement" do
      schema = remove_reference_schema(CQL::Adapter::Postgres, :remove_reference_mirror_pg)
      added = CQL::AlterTable.new(schema.tables[:comments], schema)
      remove_reference_block(added) { add_reference :editor, to: :users, null: false, on_update: :cascade }
      removed = CQL::AlterTable.new(schema.tables[:comments], schema)
      remove_reference_block(removed) { remove_reference :editor, to: :users, null: false, on_update: :cascade }

      removed.inverse_statements(schema.new_generator).should eq(added.statements(schema.new_generator))
      removed.statements(schema.new_generator).should eq(added.inverse_statements(schema.new_generator))
    end

    it "takes the names and options add_reference takes" do
      forward, inverse = remove_reference_alter(CQL::Adapter::MySql, :remove_reference_mysql) do
        remove_reference :author, to: :users, column: :written_by, index: false
        remove_reference :user, foreign_key: false, type: Int32
      end
      forward.should eq([
        "ALTER TABLE comments DROP FOREIGN KEY fk_comments_written_by",
        "ALTER TABLE comments DROP COLUMN written_by",
        "DROP INDEX idx_comments_user_id ON comments",
        "ALTER TABLE comments DROP COLUMN user_id",
      ])
      inverse.should eq([
        "ALTER TABLE comments ADD COLUMN user_id INT",
        "CREATE INDEX idx_comments_user_id ON comments (user_id)",
        "ALTER TABLE comments ADD COLUMN written_by BIGINT",
        "ALTER TABLE comments ADD CONSTRAINT fk_comments_written_by FOREIGN KEY (written_by) REFERENCES users (id) ON DELETE NO ACTION ON UPDATE NO ACTION",
      ])
    end

    it "forgets the column in the table's declaration" do
      schema = remove_reference_schema(CQL::Adapter::Postgres, :remove_reference_declared_pg)
      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      alter_table.remove_reference_column :user_id, references: :users
      comments = schema.tables[:comments]
      comments.columns.has_key?(:user_id).should be_false
      comments.foreign_keys.should be_empty
      comments.indexes.map(&.keys).should eq([[:commentable_type, :commentable_id]])

      alter_table.remove_polymorphic_reference :commentable_id, :commentable_type
      comments.indexes.should be_empty
      comments.columns.keys.should eq(%i[id created_at updated_at])
    end

    it "drops the key a table block's references declared, by the name both derive" do
      comments = remove_reference_schema(CQL::Adapter::Postgres, :remove_reference_named_pg).tables[:comments]
      comments.create_statements.first.should contain("CONSTRAINT fk_comments_user_id FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE")
      comments.foreign_keys.map(&.constraint_name).should eq(["fk_comments_user_id"])
    end

    it "leaves the key's name to the database when the derived one is no plain identifier or too long" do
      schema = CQL::Schema.new(:remove_reference_quoted_pg, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres, quote_identifiers: true)
      schema.table(:users) { primary :id, Int64 }
      odd = schema.table(:"order-items") { reference_column :user_id, references: :users, index: false }
      odd.foreign_keys.map(&.name).should eq([nil])
      odd.create_statements.first.should contain(%(FOREIGN KEY ("user_id") REFERENCES "users" ("id")))

      long = schema.table(:a_table_with_a_name_of_forty_characters_) { reference_column :a_column_of_thirty_characters_, references: :users, index: false }
      long.foreign_keys.map(&.name).should eq([nil])
    end

    it "keeps the comment for the inverse, set after the column is back" do
      _, inverse = remove_reference_alter(CQL::Adapter::Postgres, :remove_reference_comment_pg) do
        remove_reference :user, comment: "who wrote it", foreign_key: false, index: false
      end
      inverse.should eq([
        "ALTER TABLE comments ADD COLUMN user_id BIGINT",
        "COMMENT ON COLUMN comments.user_id IS 'who wrote it'",
      ])
    end

    it "refuses the foreign key on SQLite, and removes the rest without it" do
      schema = remove_reference_schema(CQL::Adapter::SQLite, :remove_reference_sqlite)
      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      alter_table.remove_reference_column :user_id, references: :users
      expect_raises(CQL::SQLiteUnsupportedFeatureError) { alter_table.statements(schema.new_generator) }

      forward, _ = remove_reference_alter(CQL::Adapter::SQLite, :remove_reference_plain_sqlite) do
        remove_reference :user, foreign_key: false
      end
      forward.should eq([
        "DROP INDEX IF EXISTS idx_comments_user_id",
        "ALTER TABLE comments DROP COLUMN user_id /* Warning: Only works on SQLite 3.35.0+ */",
      ])
    end
  end

  describe "a polymorphic reference" do
    it "declares the id, the type and one index on the pair in a table block" do
      comments = remove_reference_schema(CQL::Adapter::Postgres, :polymorphic_pg).tables[:comments]
      comments.columns.keys.should eq(%i[id user_id commentable_id commentable_type created_at updated_at])
      comments.columns[:commentable_id].null?.should be_false
      comments.foreign_keys.map(&.references_table).should eq([:users])
      comments.create_statements.should contain(
        "CREATE INDEX IF NOT EXISTS idx_comments_commentable_type_commentable_id ON comments (commentable_type, commentable_id)")
      comments.create_statements.first.should contain("commentable_id BIGINT NOT NULL, commentable_type VARCHAR NOT NULL")
    end

    it "gives the type column a length MySQL can index" do
      comments = remove_reference_schema(CQL::Adapter::MySql, :polymorphic_mysql).tables[:comments]
      comments.create_statements.first.should contain("commentable_type VARCHAR(255) NOT NULL")
    end

    it "is added to and removed from an existing table" do
      forward, inverse = remove_reference_alter(CQL::Adapter::Postgres, :polymorphic_alter_pg) do
        add_reference :subject, polymorphic: true, type: Int32
      end
      forward.should eq([
        "ALTER TABLE comments ADD COLUMN subject_id INTEGER",
        "ALTER TABLE comments ADD COLUMN subject_type VARCHAR",
        "CREATE INDEX idx_comments_subject_type_subject_id ON comments (subject_type, subject_id)",
      ])
      inverse.should eq([
        "DROP INDEX IF EXISTS idx_comments_subject_type_subject_id",
        "ALTER TABLE comments DROP COLUMN subject_type",
        "ALTER TABLE comments DROP COLUMN subject_id",
      ])

      removed, restored = remove_reference_alter(CQL::Adapter::Postgres, :polymorphic_remove_pg) do
        remove_reference :subject, polymorphic: true, type: Int32
      end
      removed.should eq(inverse)
      restored.should eq(forward)
    end

    it "passes null: and index: on to the inverse of a removal" do
      forward, inverse = remove_reference_alter(CQL::Adapter::Postgres, :polymorphic_options_pg) do
        remove_reference :subject, polymorphic: true, null: false, index: false, foreign_key: false
      end
      forward.should eq([
        "ALTER TABLE comments DROP COLUMN subject_type",
        "ALTER TABLE comments DROP COLUMN subject_id",
      ])
      inverse.should eq([
        "ALTER TABLE comments ADD COLUMN subject_id BIGINT NOT NULL",
        "ALTER TABLE comments ADD COLUMN subject_type VARCHAR NOT NULL",
      ])
    end

    it "refuses foreign_key: true" do
      schema = remove_reference_schema(CQL::Adapter::Postgres, :polymorphic_key_pg)
      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      expect_raises(ArgumentError, "has no foreign key") do
        alter_table.add_polymorphic_reference :subject_id, :subject_type, foreign_key: true
      end
      expect_raises(ArgumentError, "has no foreign key") do
        schema.tables[:comments].polymorphic_reference :owner_id, :owner_type, foreign_key: true
      end
    end

    it "runs on SQLite, which needs no foreign key for it" do
      forward, _ = remove_reference_alter(CQL::Adapter::SQLite, :polymorphic_sqlite) do
        add_reference :subject, polymorphic: true, null: false, index: false
      end
      forward.size.should eq(2)
      forward.first.should contain("subject_id BIGINT NOT NULL")
    end

    {
      "references :commentable, polymorphic: true, to: :posts"                                       => "leave out to: and column:",
      "references :commentable, polymorphic: true, on_delete: :cascade"                              => "leave out on_delete:",
      "references :commentable, polymorphic: true, deferrable: :deferred"                            => "leave out deferrable:",
      "references :commentable, polymorphic: 1"                                                      => "polymorphic: takes true or false",
      "schema.alter(:comments) { remove_reference :commentable, polymorphic: true, column: :owner }" => "leave out to: and column:",
    }.each do |body, message|
      it "does not compile: #{body}" do
        success, _, error = Snippets.compile <<-CRYSTAL
          require "./src/cql"
          schema = CQL::Schema.new(:snippet, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
          schema.table :comments do
            primary :id, Int64
            #{body.starts_with?("schema") ? "" : body}
          end
          #{body.starts_with?("schema") ? body : ""}
          CRYSTAL
        success.should be_false
        error.should contain(message)
      end
    end
  end

  describe "remove_timestamps" do
    it "drops updated_at and created_at, and its inverse is add_timestamps" do
      forward, inverse = remove_reference_alter(CQL::Adapter::Postgres, :remove_timestamps_pg) do
        remove_timestamps
      end
      forward.should eq([
        "ALTER TABLE comments DROP COLUMN updated_at",
        "ALTER TABLE comments DROP COLUMN created_at",
      ])
      inverse.should eq([
        "ALTER TABLE comments ADD COLUMN created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP NOT NULL",
        "ALTER TABLE comments ADD COLUMN updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP NOT NULL",
      ])
    end

    it "passes null: and precision: on to the inverse" do
      _, inverse = remove_reference_alter(CQL::Adapter::Postgres, :remove_timestamps_options_pg) do
        remove_timestamps null: true, precision: 6
      end
      inverse.should eq([
        "ALTER TABLE comments ADD COLUMN created_at TIMESTAMP(6) DEFAULT CURRENT_TIMESTAMP",
        "ALTER TABLE comments ADD COLUMN updated_at TIMESTAMP(6) DEFAULT CURRENT_TIMESTAMP",
      ])
    end

    it "drops them on SQLite, where only the inverse is refused" do
      schema = remove_reference_schema(CQL::Adapter::SQLite, :remove_timestamps_sqlite)
      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      alter_table.remove_timestamps
      alter_table.statements(schema.new_generator).size.should eq(2)
      expect_raises(CQL::SQLiteUnsupportedFeatureError) { alter_table.inverse_statements(schema.new_generator) }
    end
  end

  describe "in a migration" do
    it "removes references and a join table on SQLite, and rolls them back" do
      with_remove_reference_migrator(RemoveReferenceSpecCreate, RemoveReferenceSpecRemove) do |migrator, schema|
        RemoveReferenceSpecMigration.foreign_keys = false
        migrator.up_to(1_i64)
        db = schema.database
        db.columns(:rr_comments).map(&.name).should eq(%w[id commentable_id commentable_type])
        db.index?(:rr_comments, [:commentable_type, :commentable_id]).should be_true
        db.columns(:rr_posts).map(&.name).should eq(%w[id rr_tag_id subject_id subject_type])
        db.columns(:rr_posts_rr_tags).map(&.name).should eq(%w[rr_post_id rr_tag_id note])

        migrator.up
        db.columns(:rr_posts).map(&.name).should eq(["id"])
        db.indexes(:rr_posts).should be_empty
        db.table?(:rr_posts_rr_tags).should be_false
        schema.tables.has_key?(:rr_posts_rr_tags).should be_false
        schema.tables[:rr_posts].columns.keys.should eq([:id])

        migrator.rollback
        # The columns come back last removed first.
        db.columns(:rr_posts).map(&.name).should eq(%w[id subject_id subject_type rr_tag_id])
        db.index?(:rr_posts, [:rr_tag_id]).should be_true
        db.index?(:rr_posts, [:subject_type, :subject_id]).should be_true
        schema.tables[:rr_posts].columns.keys.should eq(%i[id subject_id subject_type rr_tag_id])
        schema.tables.has_key?(:rr_posts_rr_tags).should be_true
        db.columns(:rr_posts_rr_tags).map(&.name).should eq(%w[rr_post_id rr_tag_id note])
        db.indexes(:rr_posts_rr_tags).map { |index| {index.columns, index.unique?} }.should eq([{["rr_post_id", "rr_tag_id"], true}])
        db.foreign_keys(:rr_posts_rr_tags).map { |key| {key.columns, key.references_table} }.sort!.should eq([
          {["rr_post_id"], "rr_posts"}, {["rr_tag_id"], "rr_tags"},
        ])

        migrator.rollback
        db.tables.reject(&.includes?("schema_migrations")).should be_empty
      end
    end

    it "removes a reference with its foreign key and timestamps on a live PostgreSQL, and rolls them back" do
      require_postgres!
      schema = CQL::Schema.new(:remove_reference_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      tables = %w[rr_notes rr_posts_rr_tags rr_comments rr_posts rr_tags]
      begin
        tables.each { |name| schema.exec("DROP TABLE IF EXISTS #{name} CASCADE") }
        RemoveReferenceSpecMigration.foreign_keys = true
        create, remove = RemoveReferenceSpecCreate.new(schema), RemoveReferenceSpecRemove.new(schema)
        db = schema.database

        create.up
        schema.alter(:rr_tags) { add_timestamps }
        db.foreign_keys(:rr_posts).map { |key| {key.columns, key.references_table} }.should eq([{["rr_tag_id"], "rr_tags"}])

        remove.up
        db.columns(:rr_posts).map(&.name).should eq(["id"])
        db.foreign_keys(:rr_posts).should be_empty
        db.indexes(:rr_posts).should be_empty
        db.columns(:rr_tags).map(&.name).should eq(["id"])
        db.table?(:rr_posts_rr_tags).should be_false

        schema.table(:rr_notes) do
          primary :id, Int64
          references :rr_tag, on_delete: :cascade
        end
        schema.rr_notes.create!
        schema.alter(:rr_notes) { remove_reference :rr_tag, on_delete: :cascade }
        db.columns(:rr_notes).map(&.name).should eq(["id"])

        remove.down
        db.columns(:rr_posts).map(&.name).should eq(%w[id subject_id subject_type rr_tag_id])
        db.foreign_keys(:rr_posts).map { |key| {key.columns, key.references_table} }.should eq([{["rr_tag_id"], "rr_tags"}])
        db.index?(:rr_posts, [:subject_type, :subject_id]).should be_true
        db.columns(:rr_tags).map(&.name).should eq(%w[id created_at updated_at])
        db.foreign_keys(:rr_posts_rr_tags).size.should eq(2)
      ensure
        RemoveReferenceSpecMigration.foreign_keys = false
        tables.each { |name| schema.exec("DROP TABLE IF EXISTS #{name} CASCADE") }
        schema.close
      end
    end

    it "cannot remove on SQLite a reference whose foreign key the table block declared" do
      with_remove_reference_migrator(RemoveReferenceSpecCreate) do |_, schema|
        schema.table(:rr_owners) { primary :id, Int64 }
        schema.table(:rr_pets) do
          primary :id, Int64
          references :rr_owner
        end
        schema.rr_owners.create!
        schema.rr_pets.create!
        expect_raises(Exception, /foreign key|FOREIGN KEY/i) do
          schema.alter(:rr_pets) { remove_reference :rr_owner, foreign_key: false }
        end
        schema.database.column?(:rr_pets, :rr_owner_id).should be_true
      end
    end

    it "does not compile a join table of a table with itself without its columns" do
      success, _, error = Snippets.compile <<-CRYSTAL
        require "./src/cql"
        schema = CQL::Schema.new(:snippet, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
        class SelfJoin < CQL::BaseMigration
          def self.version : Int64
            1_i64
          end

          def change
            drop_join_table :users, :users
          end
        end
        SelfJoin.new(schema).up
        CRYSTAL
      success.should be_false
      error.should contain("drop_join_table :users, :users joins a table to itself")
    end
  end
end
