require "file_utils"

class SetupSpecCreateNotes < CQL::BaseMigration
  def self.version : Int64
    100_i64
  end

  def change
    create_table :notes do
      primary :id, Int64
      text :body
      index :body, unique: true
    end
  end
end

class SetupSpecCreateTags < CQL::BaseMigration
  def self.version : Int64
    200_i64
  end

  def change
    create_table :tags do
      primary :id, Int64
      text :label
    end
  end
end

# Helpers for the database task specs.
module DatabaseTaskSpec
  # Two migrations: a `notes` table with a unique index, then a `tags` table.
  MIGRATIONS = [SetupSpecCreateNotes, SetupSpecCreateTags] of CQL::BaseMigration.class

  # Makes the current environment a protected one for the block.
  def self.with_protected_environment(&)
    previous = CQL.config.protected_environments
    CQL.config.protected_environments = [CQL.config.env]
    begin
      yield
    ensure
      CQL.config.protected_environments = previous
      ENV.delete("CQL_ALLOW_DESTRUCTIVE")
    end
  end

  # A temporary directory for the block, removed afterwards.
  def self.directory(&)
    directory = File.join(Dir.tempdir, "cql_database_tasks_#{Process.pid}_#{Random::Secure.hex(4)}")
    Dir.mkdir_p(directory)
    begin
      yield directory
    ensure
      FileUtils.rm_rf(directory)
    end
  end

  # Runs the block with *migrations* as the loaded ones.
  def self.with_migrations(migrations : Array(CQL::BaseMigration.class), &)
    original = CQL::Migrator.migrations
    CQL::Migrator.migrations = migrations
    begin
      yield
    ensure
      CQL::Migrator.migrations = original
    end
  end
end
