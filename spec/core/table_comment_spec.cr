require "../spec_helper"

abstract class CommentSpecMigration < CQL::BaseMigration
end

class CommentSpecCreate < CommentSpecMigration
  def self.version : Int64
    1_i64
  end

  def change
    create_table :cmt_migrated, comment: "made by a migration" do
      primary :id, Int64
      text :note, comment: "free text"
    end
  end
end

class CommentSpecChange < CommentSpecMigration
  def self.version : Int64
    2_i64
  end

  def change
    change_table_comment :cmt_migrated, "changed by a migration", from: "made by a migration"
    change_comment :cmt_migrated, :note, nil, from: "free text"
  end
end

class CommentSpecOneWay < CommentSpecMigration
  def self.version : Int64
    3_i64
  end

  def change
    change_comment :cmt_migrated, :note, "what it was is not said"
  end
end

private def comment_schema(adapter : CQL::Adapter, name : Symbol) : CQL::Schema
  schema = case adapter
           in .sq_lite?
             CQL::Schema.new(name, "sqlite3://%3Amemory%3A?initial_pool_size=0", adapter)
           in .my_sql?
             CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter,
               source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
           in .postgres?, .cockroach_db?
             CQL::Schema.new(name, "postgres://localhost:1/none?initial_pool_size=0", adapter)
           end
  schema.table :cmt_posts do
    table_comment "it's one row per post"
    primary :id, Int64
    varchar :status, size: 20, comment: "draft or live"
    integer :views, null: true
  end
  schema
end

private def comment_alter(schema : CQL::Schema, &) : CQL::AlterTable
  alter_table = CQL::AlterTable.new(schema.tables[:cmt_posts], schema)
  with alter_table yield
  alter_table
end

private def with_comment_migrator(schema : CQL::Schema, *migrations : CQL::BaseMigration.class, &)
  original = CQL::Migrator.migrations
  begin
    CQL::Migrator.migrations = migrations.to_a.map(&.as(CQL::BaseMigration.class))
    yield CQL::Migrator.new(schema, CQL::MigratorConfig.new(migration_table_name: :cmt_migrations, auto_sync: false))
  ensure
    CQL::Migrator.migrations = original
  end
end

private def with_comment_sqlite(name : Symbol, &)
  db_file = File.join(Dir.tempdir, "cql_table_comment_#{Process.pid}_#{Random::Secure.hex(4)}.db")
  schema = CQL::Schema.new(name, "sqlite3://#{db_file}", CQL::Adapter::SQLite)
  begin
    yield schema
  ensure
    # The SQLite driver raises a failed statement's error once more when its connection closes.
    begin
      schema.close
    rescue SQLite3::Exception
    end
    File.delete(db_file) if File.exists?(db_file)
  end
end

describe "table and column comments" do
  describe "when a table is created" do
    it "sets the table's comment before the columns' on PostgreSQL and CockroachDB" do
      {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB}.each do |adapter|
        statements = comment_schema(adapter, adapter.postgres? ? :cmt_create_pg : :cmt_create_crdb).cmt_posts.create_statements
        statements.first.should_not contain("COMMENT")
        statements[1..].should eq([
          %(COMMENT ON TABLE cmt_posts IS 'it''s one row per post'),
          %(COMMENT ON COLUMN cmt_posts.status IS 'draft or live'),
        ])
      end
    end

    it "keeps it in CREATE TABLE on MySQL" do
      statements = comment_schema(CQL::Adapter::MySql, :cmt_create_mysql).cmt_posts.create_statements
      statements.size.should eq(1)
      statements.first.should end_with(") COMMENT='it''s one row per post'")
    end

    it "keeps it in the declaration only on SQLite" do
      schema = comment_schema(CQL::Adapter::SQLite, :cmt_create_sqlite)
      statements = schema.cmt_posts.create_statements
      statements.size.should eq(1)
      statements.first.should_not contain("COMMENT")
      schema.cmt_posts.table_comment.should eq("it's one row per post")
    end

    it "escapes backslashes, quotes and line breaks in the comment on every database that keeps one" do
      text = "a\\b'c\nd"
      postgres = CQL::Schema.new(:cmt_escape_pg, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
      postgres.table(:cmt_odd, comment: text) { primary :id, Int64 }
      postgres.cmt_odd.create_statements.last.should eq("COMMENT ON TABLE cmt_odd IS E'a\\\\b''c\nd'")
      alter_table = CQL::AlterTable.new(postgres.tables[:cmt_odd], postgres)
      alter_table.change_table_comment text
      alter_table.statements(postgres.new_generator).should eq(["COMMENT ON TABLE cmt_odd IS E'a\\\\b''c\nd'"])

      mysql = CQL::Schema.new(:cmt_escape_mysql, "mysql://localhost/cql_spec", CQL::Adapter::MySql,
        source: CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0")))
      mysql.table(:cmt_odd, comment: text) do
        primary :id, Int64
        integer :n
      end
      mysql.cmt_odd.create_statements.first.should end_with(") COMMENT='a\\\\b''c\nd'")
      alter_table = CQL::AlterTable.new(mysql.tables[:cmt_odd], mysql)
      alter_table.change_table_comment text
      alter_table.change_comment :n, text
      alter_table.statements(mysql.new_generator).should eq([
        "ALTER TABLE cmt_odd COMMENT = 'a\\\\b''c\nd'",
        "ALTER TABLE cmt_odd MODIFY COLUMN n INT NOT NULL COMMENT 'a\\\\b''c\nd'",
      ])
    end

    it "takes the comment as an argument of Schema#table, and has none unless one is given" do
      schema = CQL::Schema.new(:cmt_argument, "postgres://localhost:1/none?initial_pool_size=0", CQL::Adapter::Postgres)
      schema.table(:cmt_logs, comment: "append only") { primary :id, Int64 }
      schema.table(:cmt_plain) { primary :id, Int64 }
      schema.cmt_logs.create_statements.last.should eq(%(COMMENT ON TABLE cmt_logs IS 'append only'))
      schema.cmt_plain.table_comment.should be_nil
      schema.cmt_plain.create_statements.size.should eq(1)
    end

    it "leaves a column named comment readable by its name" do
      schema = CQL::Schema.new(:cmt_column, "sqlite3://%3Amemory%3A?initial_pool_size=0", CQL::Adapter::SQLite)
      schema.table(:cmt_reviews, comment: "by readers") do
        primary :id, Int64
        text :comment
      end
      schema.cmt_reviews.comment.should be_a(CQL::BaseColumn)
      schema.cmt_reviews.table_comment.should eq("by readers")
    end
  end

  describe "change_table_comment" do
    it "sets and removes the comment on PostgreSQL, and follows it in the declaration" do
      schema = comment_schema(CQL::Adapter::Postgres, :cmt_table_pg)
      generator = schema.new_generator
      alter_table = comment_alter(schema) { change_table_comment "posts, one row each" }
      alter_table.statements(generator).should eq([%(COMMENT ON TABLE cmt_posts IS 'posts, one row each')])
      schema.cmt_posts.table_comment.should eq("posts, one row each")

      comment_alter(schema) { change_table_comment nil }.statements(generator).should eq([%(COMMENT ON TABLE cmt_posts IS NULL)])
      schema.cmt_posts.table_comment.should be_nil
    end

    it "alters the table on MySQL, where no comment is an empty one" do
      schema = comment_schema(CQL::Adapter::MySql, :cmt_table_mysql)
      generator = schema.new_generator
      comment_alter(schema) { change_table_comment "it's posts" }.statements(generator)
        .should eq(["ALTER TABLE cmt_posts COMMENT = 'it''s posts'"])
      comment_alter(schema) { change_table_comment nil }.statements(generator)
        .should eq(["ALTER TABLE cmt_posts COMMENT = ''"])
    end

    it "runs nothing on SQLite and still changes the declaration" do
      schema = comment_schema(CQL::Adapter::SQLite, :cmt_table_sqlite)
      alter_table = comment_alter(schema) { change_table_comment "posts" }
      alter_table.statements(schema.new_generator).should be_empty
      schema.cmt_posts.table_comment.should eq("posts")
    end

    it "gives the declaration its comments back when the block fails" do
      with_comment_sqlite(:cmt_table_restore) do |schema|
        schema.table :cmt_kept, comment: "as it was" do
          primary :id, Int64
          text :note, comment: "a note"
        end
        schema.cmt_kept.create!
        expect_raises(Exception) do
          schema.alter :cmt_kept do
            change_table_comment "never kept"
            change_comment :note, "never kept"
            rename_column :missing, :other
          end
        end
        schema.cmt_kept.table_comment.should eq("as it was")
        schema.cmt_kept.columns[:note].comment.should eq("a note")

        expect_raises(Exception, "undo it") do
          schema.transaction do
            schema.alter(:cmt_kept) { change_table_comment "inside a transaction" }
            schema.cmt_kept.table_comment.should eq("inside a transaction")
            raise "undo it"
          end
        end
        schema.cmt_kept.table_comment.should eq("as it was")
      end
    end

    it "is reversed with from:, and refuses without it" do
      schema = comment_schema(CQL::Adapter::Postgres, :cmt_table_inverse)
      generator = schema.new_generator
      reversible = comment_alter(schema) { change_table_comment "new", from: "it's one row per post" }
      reversible.inverse_statements(generator).should eq([%(COMMENT ON TABLE cmt_posts IS 'it''s one row per post')])

      back_to_none = comment_alter(schema) { change_table_comment "newer", from: nil }
      back_to_none.inverse_statements(generator).should eq([%(COMMENT ON TABLE cmt_posts IS NULL)])

      one_way = comment_alter(schema) { change_table_comment "newest" }
      error = expect_raises(CQL::IrreversibleMigration) { one_way.inverse_statements(generator) }
      error.message.to_s.should contain("change_table_comment")
      error.message.to_s.should contain("from:")
    end
  end

  describe "change_comment" do
    it "sets and removes a column's comment on PostgreSQL and CockroachDB" do
      {CQL::Adapter::Postgres, CQL::Adapter::CockroachDB}.each do |adapter|
        schema = comment_schema(adapter, adapter.postgres? ? :cmt_column_pg : :cmt_column_crdb)
        generator = schema.new_generator
        alter_table = comment_alter(schema) do
          change_comment :status, "draft, live or archived"
          change_comment :views, "it's a count"
        end
        alter_table.statements(generator).should eq([
          %(COMMENT ON COLUMN cmt_posts.status IS 'draft, live or archived'),
          %(COMMENT ON COLUMN cmt_posts.views IS 'it''s a count'),
        ])
        schema.cmt_posts.columns[:status].comment.should eq("draft, live or archived")

        comment_alter(schema) { change_comment :status, nil }.statements(generator)
          .should eq([%(COMMENT ON COLUMN cmt_posts.status IS NULL)])
        schema.cmt_posts.columns[:status].comment.should be_nil
      end
    end

    it "restates the column on MySQL, keeping its type, null rule and other options" do
      schema = comment_schema(CQL::Adapter::MySql, :cmt_column_mysql)
      generator = schema.new_generator
      comment_alter(schema) { change_comment :status, "draft, live or archived" }.statements(generator)
        .should eq(["ALTER TABLE cmt_posts MODIFY COLUMN status VARCHAR(20) NOT NULL COMMENT 'draft, live or archived'"])
      comment_alter(schema) { change_comment :status, nil }.statements(generator)
        .should eq(["ALTER TABLE cmt_posts MODIFY COLUMN status VARCHAR(20) NOT NULL"])
    end

    it "runs nothing on SQLite and still changes the declaration" do
      schema = comment_schema(CQL::Adapter::SQLite, :cmt_column_sqlite)
      alter_table = comment_alter(schema) { change_comment :status, "kept in the declaration" }
      alter_table.statements(schema.new_generator).should be_empty
      schema.cmt_posts.columns[:status].comment.should eq("kept in the declaration")
    end

    it "is reversed with from:, and refuses without it" do
      schema = comment_schema(CQL::Adapter::Postgres, :cmt_column_inverse)
      generator = schema.new_generator
      reversible = comment_alter(schema) do
        change_comment :status, "new", from: "draft or live"
        change_comment :views, "a count", from: nil
      end
      reversible.inverse_statements(generator).should eq([
        %(COMMENT ON COLUMN cmt_posts.views IS NULL),
        %(COMMENT ON COLUMN cmt_posts.status IS 'draft or live'),
      ])

      mysql = comment_schema(CQL::Adapter::MySql, :cmt_column_inverse_mysql)
      comment_alter(mysql) { change_comment :status, "new", from: "draft or live" }.inverse_statements(mysql.new_generator)
        .should eq(["ALTER TABLE cmt_posts MODIFY COLUMN status VARCHAR(20) NOT NULL COMMENT 'draft or live'"])

      one_way = comment_alter(schema) { change_comment :status, "newest" }
      error = expect_raises(CQL::IrreversibleMigration) { one_way.inverse_statements(generator) }
      error.message.to_s.should contain("change_comment :status")
      error.message.to_s.should contain("from:")
    end

    it "names the column and the table when the column is not declared" do
      schema = comment_schema(CQL::Adapter::Postgres, :cmt_column_unknown)
      error = expect_raises(CQL::Error) { comment_alter(schema) { change_comment :statuz, "typo" } }
      error.message.to_s.should contain("cmt_posts has no column statuz for change_comment")
    end

    it "keeps the comment through a later change of the same column" do
      schema = comment_schema(CQL::Adapter::MySql, :cmt_column_later)
      alter_table = comment_alter(schema) do
        change_comment :views, "a count"
        change_null :views, false
      end
      alter_table.statements(schema.new_generator).last.should eq("ALTER TABLE cmt_posts MODIFY COLUMN views INT NOT NULL COMMENT 'a count'")
    end
  end

  describe "in a migration" do
    it "goes up and down on SQLite, where only the declarations carry the comments" do
      with_comment_sqlite(:cmt_migration_sqlite) do |schema|
        with_comment_migrator(schema, CommentSpecCreate, CommentSpecChange) do |migrator|
          migrator.up
          schema.cmt_migrated.table_comment.should eq("changed by a migration")
          schema.cmt_migrated.columns[:note].comment.should be_nil

          migrator.rollback
          schema.cmt_migrated.table_comment.should eq("made by a migration")
          schema.cmt_migrated.columns[:note].comment.should eq("free text")
        end
      end
    end

    it "refuses to revert a comment change that does not say what it replaced" do
      with_comment_sqlite(:cmt_migration_one_way) do |schema|
        with_comment_migrator(schema, CommentSpecCreate, CommentSpecOneWay) do |migrator|
          migrator.up
          error = expect_raises(CQL::IrreversibleMigration, /change_comment :note/) { migrator.rollback }
          error.message.to_s.should contain("from:")
          schema.cmt_migrated.columns[:note].comment.should eq("what it was is not said")
          migrator.applied_migrations.map(&.version).should eq([1_i64, 3_i64])
        end
      end
    end

    it "sets, changes and restores the comments on a live PostgreSQL" do
      require_postgres!
      schema = CQL::Schema.new(:cmt_migration_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP TABLE IF EXISTS cmt_migrated")
        schema.exec("DROP TABLE IF EXISTS cmt_migrations")
        with_comment_migrator(schema, CommentSpecCreate, CommentSpecChange) do |migrator|
          migrator.up_to(1_i64)
          schema.database.table(:cmt_migrated).comment.should eq("made by a migration")

          migrator.up
          schema.database.table(:cmt_migrated).comment.should eq("changed by a migration")
          schema.database.columns(:cmt_migrated).find!(&.name.==("note")).comment.should be_nil

          migrator.rollback
          schema.database.table(:cmt_migrated).comment.should eq("made by a migration")
          schema.database.columns(:cmt_migrated).find!(&.name.==("note")).comment.should eq("free text")
        end
      ensure
        schema.exec("DROP TABLE IF EXISTS cmt_migrated")
        schema.exec("DROP TABLE IF EXISTS cmt_migrations")
        schema.close
      end
    end
  end

  describe "read back from a live PostgreSQL" do
    it "gives the table's comment, nil for none, and writes it in the dump" do
      require_postgres!
      schema = CQL::Schema.new(:cmt_live_pg, postgres_database_url, CQL::Adapter::Postgres)
      begin
        schema.exec("DROP TABLE IF EXISTS cmt_live")
        schema.exec("DROP TABLE IF EXISTS cmt_bare")
        odd = %(it's the \\ "table"\nand \#{not} this)
        schema.table :cmt_live, comment: odd do
          primary :id, Int64
          text :name, comment: "a name"
        end
        schema.table(:cmt_bare) { primary :id, Int64 }
        schema.cmt_live.create!
        schema.cmt_bare.create!

        schema.database.table(:cmt_live).comment.should eq(odd)
        schema.database.table(:cmt_bare).comment.should be_nil

        content = CQL::SchemaDump.new(schema).generate_schema_content(:CmtLive, :cmt_live)
        content.should contain("  table :cmt_live do\n    table_comment #{odd.inspect}\n    primary :id")
        content.should contain(%q(table_comment "it's the \\ \"table\"\nand \#{not} this"))
        content.should contain("  table :cmt_bare do\n    primary :id")

        schema.alter(:cmt_live) { change_table_comment "renamed" }
        schema.database.table(:cmt_live).comment.should eq("renamed")
        schema.alter(:cmt_live) { change_comment :name, "the name" }
        schema.database.columns(:cmt_live).find!(&.name.==("name")).comment.should eq("the name")
        schema.alter(:cmt_live) { change_table_comment nil }
        schema.database.table(:cmt_live).comment.should be_nil
      ensure
        schema.exec("DROP TABLE IF EXISTS cmt_live")
        schema.exec("DROP TABLE IF EXISTS cmt_bare")
        schema.close
      end
    end
  end
end
