require "../spec_helper"

abstract class ReferencesSpecMigration < CQL::BaseMigration
end

class ReferencesSpecCreate < ReferencesSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :ref_posts do
      primary :id, Int64
    end
    create_table :ref_tags do
      primary :id, Int64
    end
    create_table :ref_comments do
      primary :id, Int64
      references :ref_post, on_delete: :cascade
      references :parent, to: :ref_comments, null: true, index: false
    end
    create_join_table :ref_posts, :ref_tags
    create_join_table :ref_tags, :ref_comments, table_name: :ref_labels, columns: {:label_id, :comment_id} do
      text :note, null: true
    end
  end
end

class ReferencesSpecAlter < ReferencesSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    add_reference :ref_posts, :ref_tag, foreign_key: ReferencesSpecAlter.foreign_keys?
    add_timestamps :ref_tags if ReferencesSpecAlter.foreign_keys?
  end

  # SQLite adds neither a foreign key nor a current-time default to an existing table.
  class_property? foreign_keys = false
end

private def references_schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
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
  schema.table :categories do
    primary :id, Int64
  end
  schema.table :comments do
    primary :id, Int64
    references :user, on_delete: :cascade
    references :category, null: true, foreign_key: false
    references :author, to: :users, column: :written_by, index: false
  end
  schema.table :notes do
    primary :id, Int64
    references :comment
    references :user, type: Int32, on_update: :cascade
  end
  schema
end

private def with_references_migrator(*migrations : CQL::BaseMigration.class, &)
  original = CQL::Migrator.migrations
  db_file = File.join(Dir.tempdir, "cql_references_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(:references_live, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    CQL::Migrator.migrations = migrations.to_a.map(&.as(CQL::BaseMigration.class))
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(auto_sync: false)), schema
  ensure
    CQL::Migrator.migrations = original
    schema.close
    File.delete(db_file) if File.exists?(db_file)
  end
end

private def references_spec_block(alter_table : CQL::AlterTable, &)
  with alter_table yield
end

describe "references" do
  it "derives regular names" do
    CQL::Inflector.pluralize(:user).should eq(:users)
    CQL::Inflector.pluralize(:category).should eq(:categories)
    CQL::Inflector.pluralize(:day).should eq(:days)
    CQL::Inflector.pluralize(:box).should eq(:boxes)
    CQL::Inflector.pluralize(:branch).should eq(:branches)
    CQL::Inflector.pluralize(:address).should eq(:addresses)
    CQL::Inflector.foreign_key(:user).should eq(:user_id)
    CQL::Inflector.join_key(:users).should eq(:user_id)
    CQL::Inflector.join_key(:boxes).should eq(:box_id)
    CQL::Inflector.join_key(:addresses).should eq(:address_id)
    CQL::Inflector.join_key(:line_items).should eq(:line_item_id)
    CQL::Inflector.join_table(:tags, :posts).should eq(:posts_tags)
  end

  # A wrong guess would create a wrongly named column or table without any error.
  describe "a name the rules could get wrong" do
    preamble = <<-CRYSTAL
      require "./src/cql"
      schema = CQL::Schema.new(:refused, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
      class Refused < CQL::BaseMigration
        def self.version : Int64
          1_i64
        end

        def change
          BODY
        end
      end
      Refused.new(schema).up
      CRYSTAL

    {
      "create_join_table :courses, :students"         => "the singular of :courses is not certain: name the columns with columns:",
      "create_join_table :users, :users"              => "joins a table to itself: name the two columns with columns:",
      "create_table(:notes) { references :person }"   => "the plural of :person is not regular: name the table with to:",
      "create_table(:notes) { references :user_id }"  => ":user_id already ends in _id",
      "create_table(:notes) { references :salesman }" => "the plural of :salesman is not regular: name the table with to:",
      "create_table(:notes) { references :users }"    => ":users looks like a plural",
      "create_join_table :indices, :users"            => "the singular of :indices is not certain",
    }.each do |body, message|
      it "does not compile: #{body}" do
        success, _, error = Snippets.compile(preamble.sub("BODY", body))
        success.should be_false
        error.should contain(message)
      end
    end

    it "compiles once the names are given" do
      body = "create_join_table :courses, :people, columns: {:course_id, :person_id}\n" \
             "create_table(:notes) { references :person, to: :people }"
      success, _, error = Snippets.compile(preamble.sub("BODY", body))
      error.should eq("")
      success.should be_true
    end
  end

  describe "in a table block" do
    it "declares the column, its index and its foreign key" do
      comments = references_schema(CQL::Adapter::Postgres, :references_pg).tables[:comments]
      comments.create_statements.should eq([
        "CREATE TABLE IF NOT EXISTS comments (id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, user_id BIGINT NOT NULL, " \
        "category_id BIGINT, written_by BIGINT NOT NULL, CONSTRAINT fk_comments_user_id FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE, " \
        "CONSTRAINT fk_comments_written_by FOREIGN KEY (written_by) REFERENCES users (id))",
        "CREATE INDEX IF NOT EXISTS idx_comments_user_id ON comments (user_id)",
        "CREATE INDEX IF NOT EXISTS idx_comments_category_id ON comments (category_id)",
      ])
      comments.columns.keys.should eq(%i[id user_id category_id written_by])
      comments.foreign_keys.map(&.references_table).should eq(%i[users users])
    end

    it "takes no option at all, and a type and on_update" do
      notes = references_schema(CQL::Adapter::Postgres, :references_notes_pg).tables[:notes]
      notes.create_statements.should eq([
        "CREATE TABLE IF NOT EXISTS notes (id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, comment_id BIGINT NOT NULL, " \
        "user_id INTEGER NOT NULL, CONSTRAINT fk_notes_comment_id FOREIGN KEY (comment_id) REFERENCES comments (id), " \
        "CONSTRAINT fk_notes_user_id FOREIGN KEY (user_id) REFERENCES users (id) ON UPDATE CASCADE)",
        "CREATE INDEX IF NOT EXISTS idx_notes_comment_id ON notes (comment_id)",
        "CREATE INDEX IF NOT EXISTS idx_notes_user_id ON notes (user_id)",
      ])
    end

    it "writes the same declaration on MySQL and SQLite" do
      mysql = references_schema(CQL::Adapter::MySql, :references_mysql).tables[:comments].create_statements
      mysql.first.should contain("user_id BIGINT NOT NULL")
      mysql.first.should contain("CONSTRAINT fk_comments_user_id FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE")
      mysql.size.should eq(3)

      sqlite = references_schema(CQL::Adapter::SQLite, :references_sqlite).tables[:comments].create_statements
      sqlite.first.should contain("user_id BIGINT NOT NULL")
      sqlite.first.should contain("FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE")
      sqlite[1..].should eq([
        "CREATE INDEX IF NOT EXISTS idx_comments_user_id ON comments (user_id)",
        "CREATE INDEX IF NOT EXISTS idx_comments_category_id ON comments (category_id)",
      ])
    end
  end

  describe "in schema.alter" do
    it "adds the column, its index and its foreign key, and undoes them last first" do
      schema = references_schema(CQL::Adapter::Postgres, :references_alter_pg)
      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      alter_table.add_reference_column :reviewer_id, references: :users, on_delete: :set_null
      generator = schema.new_generator

      alter_table.statements(generator).should eq([
        "ALTER TABLE comments ADD COLUMN reviewer_id BIGINT",
        "CREATE INDEX idx_comments_reviewer_id ON comments (reviewer_id)",
        "ALTER TABLE comments ADD CONSTRAINT fk_comments_reviewer_id FOREIGN KEY (reviewer_id) REFERENCES users (id) ON DELETE SET NULL ON UPDATE NO ACTION",
      ])
      alter_table.inverse_statements(generator).should eq([
        "ALTER TABLE comments DROP CONSTRAINT fk_comments_reviewer_id",
        "DROP INDEX IF EXISTS idx_comments_reviewer_id",
        "ALTER TABLE comments DROP COLUMN reviewer_id",
      ])
    end

    it "derives the names in a block" do
      schema = references_schema(CQL::Adapter::MySql, :references_alter_mysql)
      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      references_spec_block(alter_table) do
        add_reference :label, to: :categories, null: false, index: false
        add_reference :editor, to: :users, foreign_key: false
        add_reference :owner, to: :users
        add_timestamps null: true
      end
      alter_table.statements(schema.new_generator).should eq([
        "ALTER TABLE comments ADD COLUMN label_id BIGINT NOT NULL",
        "ALTER TABLE comments ADD CONSTRAINT fk_comments_label_id FOREIGN KEY (label_id) REFERENCES categories (id) ON DELETE NO ACTION ON UPDATE NO ACTION",
        "ALTER TABLE comments ADD COLUMN editor_id BIGINT",
        "CREATE INDEX idx_comments_editor_id ON comments (editor_id)",
        "ALTER TABLE comments ADD COLUMN owner_id BIGINT",
        "CREATE INDEX idx_comments_owner_id ON comments (owner_id)",
        "ALTER TABLE comments ADD CONSTRAINT fk_comments_owner_id FOREIGN KEY (owner_id) REFERENCES users (id) ON DELETE NO ACTION ON UPDATE NO ACTION",
        "ALTER TABLE comments ADD COLUMN created_at DATETIME(3) DEFAULT NOW(3)",
        "ALTER TABLE comments ADD COLUMN updated_at DATETIME(3) DEFAULT NOW(3)",
      ])
    end

    it "adds created_at and updated_at with the current time" do
      schema = references_schema(CQL::Adapter::Postgres, :references_timestamps_pg)
      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      alter_table.add_timestamps
      alter_table.statements(schema.new_generator).should eq([
        "ALTER TABLE comments ADD COLUMN created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP NOT NULL",
        "ALTER TABLE comments ADD COLUMN updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP NOT NULL",
      ])
      alter_table.inverse_statements(schema.new_generator).should eq([
        "ALTER TABLE comments DROP COLUMN updated_at",
        "ALTER TABLE comments DROP COLUMN created_at",
      ])
      schema.tables[:comments].columns.keys.last(2).should eq(%i[created_at updated_at])
    end

    it "refuses the foreign key of add_reference on SQLite, and adds the rest without it" do
      schema = references_schema(CQL::Adapter::SQLite, :references_add_sqlite)
      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      alter_table.add_reference_column :reviewer_id, references: :users
      expect_raises(CQL::SQLiteUnsupportedFeatureError) { alter_table.statements(schema.new_generator) }

      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      alter_table.add_reference_column :editor_id, references: :users, foreign_key: false
      alter_table.statements(schema.new_generator).should eq([
        "ALTER TABLE comments ADD COLUMN editor_id BIGINT",
        "CREATE INDEX idx_comments_editor_id ON comments (editor_id)",
      ])
    end

    it "refuses add_timestamps on SQLite, saying what to write" do
      schema = references_schema(CQL::Adapter::SQLite, :references_timestamps_sqlite)
      alter_table = CQL::AlterTable.new(schema.tables[:comments], schema)
      alter_table.add_timestamps
      error = expect_raises(CQL::SQLiteUnsupportedFeatureError) { alter_table.statements(schema.new_generator) }
      error.message.to_s.should contain("adding a column whose default is the current time")
    end
  end

  describe "in a migration" do
    it "creates references and join tables, and rolls them back" do
      with_references_migrator(ReferencesSpecCreate) do |migrator, schema|
        migrator.up
        db = schema.database
        db.columns(:ref_comments).map(&.name).should eq(%w[id ref_post_id parent_id])
        db.foreign_keys(:ref_comments).map { |key| {key.columns, key.references_table, key.on_delete} }.sort!.should eq([
          {["parent_id"], "ref_comments", "no_action"},
          {["ref_post_id"], "ref_posts", "cascade"},
        ])
        db.index?(:ref_comments, [:ref_post_id]).should be_true
        db.index?(:ref_comments, [:parent_id]).should be_false

        db.columns(:ref_posts_ref_tags).map { |column| {column.name, column.null?} }.should eq([{"ref_post_id", false}, {"ref_tag_id", false}])
        db.index?(:ref_posts_ref_tags, [:ref_post_id, :ref_tag_id]).should be_true
        db.indexes(:ref_posts_ref_tags).map(&.unique?).should eq([true])
        db.foreign_keys(:ref_posts_ref_tags).map { |key| {key.columns, key.references_table} }.sort!.should eq([
          {["ref_post_id"], "ref_posts"}, {["ref_tag_id"], "ref_tags"},
        ])
        db.columns(:ref_labels).map(&.name).should eq(%w[label_id comment_id note])
        db.foreign_keys(:ref_labels).map { |key| {key.columns, key.references_table} }.sort!.should eq([
          {["comment_id"], "ref_comments"}, {["label_id"], "ref_tags"},
        ])

        migrator.rollback
        db.tables.reject(&.includes?("schema_migrations")).should be_empty
      end
    end

    it "adds a reference to an existing table, and rolls it back" do
      with_references_migrator(ReferencesSpecCreate, ReferencesSpecAlter) do |migrator, schema|
        ReferencesSpecAlter.foreign_keys = false
        migrator.up
        db = schema.database
        db.column?(:ref_posts, :ref_tag_id).should be_true
        db.index?(:ref_posts, [:ref_tag_id]).should be_true

        migrator.rollback
        db.column?(:ref_posts, :ref_tag_id).should be_false
        db.index?(:ref_posts, [:ref_tag_id]).should be_false
        schema.tables[:ref_posts].columns.keys.should eq([:id])
      end
    end

    it "adds a reference with its foreign key and timestamps on a live PostgreSQL, and rolls them back" do
      require_postgres!
      schema = CQL::Schema.new(:references_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      tables = %w[ref_labels ref_posts_ref_tags ref_comments ref_posts ref_tags]
      begin
        tables.each { |name| schema.exec("DROP TABLE IF EXISTS #{name} CASCADE") }
        ReferencesSpecAlter.foreign_keys = true
        create, alter = ReferencesSpecCreate.new(schema), ReferencesSpecAlter.new(schema)
        db = schema.database

        create.up
        alter.up
        db.foreign_keys(:ref_posts).map { |key| {key.columns, key.references_table} }.should eq([{["ref_tag_id"], "ref_tags"}])
        db.index?(:ref_posts, [:ref_tag_id]).should be_true
        db.columns(:ref_tags).map(&.name).should eq(%w[id created_at updated_at])
        db.indexes(:ref_posts_ref_tags).map { |index| {index.columns, index.unique?} }.should eq([{["ref_post_id", "ref_tag_id"], true}])

        alter.down
        db.columns(:ref_posts).map(&.name).should eq(["id"])
        db.foreign_keys(:ref_posts).should be_empty
        db.columns(:ref_tags).map(&.name).should eq(["id"])

        create.down
        tables.each { |name| db.table?(name).should be_false }
      ensure
        ReferencesSpecAlter.foreign_keys = false
        tables.each { |name| schema.exec("DROP TABLE IF EXISTS #{name} CASCADE") }
        schema.close
      end
    end
  end
end
