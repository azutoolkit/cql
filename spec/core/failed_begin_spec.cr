require "../spec_helper"

describe "a transaction whose BEGIN fails" do
  it "does not leave the connection marked as in a transaction" do
    db_file = File.join(Dir.tempdir, "cql_failed_begin_#{Process.pid}_#{Random::Secure.hex(4)}.db")
    schema = CQL::Schema.new(:failed_begin, "sqlite3://#{db_file}?max_pool_size=1", CQL::Adapter::SQLite)
    begin
      # SQLite refuses BEGIN inside the transaction this statement left open on the only connection
      schema.with_connection(&.exec("BEGIN"))
      expect_raises(SQLite3::Exception, "within a transaction") { schema.transaction { } }
      schema.with_connection(&.exec("ROLLBACK"))

      schema.transaction { 1 }.should eq(1)
    ensure
      # SQLite reports the failed BEGIN again when its statement is finalized
      schema.close rescue nil
      File.delete(db_file) if File.exists?(db_file)
    end
  end

  it "leaves the mark alone when crystal-db refused a second transaction: it belongs to the open one" do
    db_file = File.join(Dir.tempdir, "cql_refused_begin_#{Process.pid}_#{Random::Secure.hex(4)}.db")
    source = CQL::DatabaseSource.new(DB.open("sqlite3://#{db_file}?max_pool_size=1"))
    begin
      source.using_connection(&.begin_transaction)
      2.times { expect_raises(DB::Error, /\AThere is an existing transaction/) { source.transaction { } } }
    ensure
      source.close rescue nil
      File.delete(db_file) if File.exists?(db_file)
    end
  end
end
