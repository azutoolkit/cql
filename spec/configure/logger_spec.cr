require "../spec_helper"

LateLoggerDB = CQL::Schema.define(:late_logger_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("late_logger.db")) do
  table :late_things do
    primary :id, Int64, auto_increment: true
    text :name
  end
end

describe "CQL.config.logger" do
  after_each { CQL.reset_config! }

  it "is read when a line is logged, so a logger set after CQL is loaded receives it" do
    backend = Log::MemoryBackend.new
    CQL.config.logger = Log.new("cql.late", backend, :debug)

    LateLoggerDB.late_things.create!
    LateLoggerDB.late_things.drop!

    backend.entries.map(&.message).should eq(["Creating table late_things", "Dropping table late_things"])
  end

  it "does not build the shared configuration until it is used" do
    CQL.reset_config!

    CQL::Configure.configured?.should be_false
    CQL.config
    CQL::Configure.configured?.should be_true
  end
end
