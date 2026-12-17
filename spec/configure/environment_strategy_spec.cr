require "../spec_helper"

private class SmallPoolValidator < CQL::Configure::ConfigValidator
  def validate!(config : CQL::Configure::Config) : Nil
    raise ArgumentError.new("pool_size above 100 is refused here") if config.pool_size > 100
  end
end

describe CQL::Configure::EnvironmentStrategyFactory do
  it "picks the strategy of the environment, and development's for one it does not know" do
    factory = CQL::Configure::EnvironmentStrategyFactory

    factory.create("production").should be_a(CQL::Configure::ProductionStrategy)
    factory.create("test").should be_a(CQL::Configure::TestStrategy)
    factory.create("development").should be_a(CQL::Configure::DevelopmentStrategy)
    factory.create("staging").should be_a(CQL::Configure::DevelopmentStrategy)
  end
end

# A config whose values no strategy sets, so an `apply` that did nothing fails its example.
private def blank_config : CQL::Configure::Config
  CQL::Configure::Config.new.tap do |config|
    config.pool.size = 99
    config.ssl.mode = "allow"
    config.auto_sync = true
    config.verify_schema = false
    config.db = "sqlite3://./blank.db"
    config.migrations_table = :blank_migrations
    config.sqlite.journal_mode = "delete"
    config.log_level = Log::Severity::Fatal
  end
end

describe CQL::Configure::EnvironmentStrategy do
  it "production: a larger pool, SSL required, and no schema file sync" do
    config = blank_config
    CQL::Configure::ProductionStrategy.new.apply(config)

    config.pool.size.should eq(25)
    config.ssl.mode.should eq("require")
    config.auto_sync.should be_false
    config.verify_schema.should be_true
    config.log_level.should eq(Log::Severity::Info)
  end

  it "test: an in-memory SQLite database on one connection, recording migrations in the configured table" do
    config = blank_config
    CQL::Configure::TestStrategy.new.apply(config)

    config.db.should eq("sqlite3::memory:")
    config.pool.size.should eq(1)
    config.migrations_table.should eq(:blank_migrations)
    config.log_level.should eq(Log::Severity::Error)
  end

  it "development: a small pool, WAL journal and schema verification" do
    config = blank_config
    CQL::Configure::DevelopmentStrategy.new.apply(config)

    config.pool.size.should eq(5)
    config.sqlite.journal_mode.should eq("wal")
    config.verify_schema.should be_true
    config.log_level.should eq(Log::Severity::Debug)
  end
end

describe "CQL::Configure::Config#add_validator" do
  it "runs the validator with the built-in checks in validate!" do
    config = CQL::Configure::Config.new
    config.add_validator(SmallPoolValidator.new)
    config.validate!

    config.pool_size = 101

    expect_raises(ArgumentError, "pool_size above 100 is refused here") { config.validate! }
  end
end

describe "CQL::Configure::Config#validate!" do
  it "refuses an auth_methods name the PostgreSQL driver does not know, before any connection is opened" do
    config = CQL::Configure::Config.new
    config.postgres.auth_methods = "scram"
    expect_raises(ArgumentError, /auth_methods names "scram"/) { config.validate! }
  end
end
