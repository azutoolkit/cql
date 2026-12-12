require "file_utils"

# Helpers for the database task specs.
module DatabaseTaskSpec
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
