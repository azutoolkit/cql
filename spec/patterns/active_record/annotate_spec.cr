require "./spec_helper"

AnnotateDB = CQL::Schema.define(:annotate_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("annotate.db")) do
  table :annotate_posts do
    primary :id, Int64
    text :title
  end
end

class AnnotatePost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AnnotateDB, table: :annotate_posts

  property title : String = ""

  def initialize(@title = "")
  end
end

private def postgres_sql(query : CQL::Query) : String
  query.to_sql(Expression::Generator.new(CQL::Adapter::Postgres))[0]
end

describe "annotate and optimizer_hints" do
  before_each { AnnotateDB.annotate_posts.create! }
  after_each { AnnotateDB.annotate_posts.drop! }

  it "appends comments after the statement and hints after SELECT, on CQL::Query" do
    query = AnnotateDB.query.from(:annotate_posts).select(:id).distinct.limit(1).lock
      .annotate("posts#index", " feed ").optimizer_hints("MAX_EXECUTION_TIME(1000)", "NO_INDEX_MERGE(annotate_posts)")
    postgres_sql(query).should eq(
      "SELECT /*+ MAX_EXECUTION_TIME(1000) NO_INDEX_MERGE(annotate_posts) */ DISTINCT annotate_posts.id " \
      "FROM annotate_posts LIMIT $1 FOR UPDATE /* posts#index */ /* feed */")
    query.to_sql(Expression::Generator.new(CQL::Adapter::MySql))[0].should eq(
      "SELECT /*+ MAX_EXECUTION_TIME(1000) NO_INDEX_MERGE(annotate_posts) */ DISTINCT annotate_posts.id " \
      "FROM annotate_posts LIMIT ? FOR UPDATE /* posts#index */ /* feed */")
  end

  it "keeps each operand's comments inside a set operation and a subquery" do
    tagged = AnnotateDB.query.from(:annotate_posts).select(:id).annotate("inner")
    AnnotateDB.query.from(:annotate_posts).select(:id).union(tagged).to_sql[0]
      .should eq("SELECT annotate_posts.id FROM annotate_posts UNION SELECT annotate_posts.id FROM annotate_posts /* inner */")
    AnnotateDB.query.from(tagged, as: :t).annotate("outer").to_sql[0]
      .should eq("SELECT t.id FROM (SELECT annotate_posts.id FROM annotate_posts /* inner */) AS t /* outer */")
  end

  it "drops comments and hints with unscope and only" do
    query = AnnotateDB.query.from(:annotate_posts).where(id: 1).annotate("a").optimizer_hints("h")
    query.clone.unscope(:annotate).to_sql[0].should eq("SELECT /*+ h */ annotate_posts.id, annotate_posts.title FROM annotate_posts WHERE annotate_posts.id = ?")
    query.clone.unscope(:optimizer_hints).to_sql[0].should eq("SELECT annotate_posts.id, annotate_posts.title FROM annotate_posts WHERE annotate_posts.id = ? /* a */")
    query.clone.only(:where).to_sql[0].should eq("SELECT annotate_posts.id, annotate_posts.title FROM annotate_posts WHERE annotate_posts.id = ?")
  end

  it "refuses text that could end the comment" do
    query = AnnotateDB.query.from(:annotate_posts)
    expect_raises(ArgumentError, "may not contain /* or */") { query.annotate("x */ DROP TABLE annotate_posts; --") }
    expect_raises(ArgumentError, "may not contain /* or */") { query.optimizer_hints("/* nested") }
    expect_raises(ArgumentError, "is empty") { query.annotate("  ") }
    ["a\nb", "a\rb", "a\u0000b", "a\u2028b"].each do |text|
      expect_raises(ArgumentError, "line breaks or control characters") { query.annotate(text) }
    end
  end

  it "tags a relation's reads, counts and existence checks, and survives clone and merge" do
    sqls = [] of String
    CQL::Telemetry.subscribe("annotate-spec") { |event| sqls << event.sql }
    begin
      AnnotatePost.new("a").save!
      relation = AnnotatePost.where(title: "a").annotate("feed")
      relation.to_a.size.should eq(1)
      relation.count.should eq(1)
      relation.exists?.should be_true
      windowed = AnnotatePost.limit(5).annotate("page").optimizer_hints("h")
      windowed.count.should eq(1)
      windowed.count_query.to_sql[0].should start_with("SELECT /*+ h */ COUNT(*) FROM (SELECT annotate_posts.id FROM annotate_posts LIMIT ?) AS counted_rows")
      windowed.count_query.to_sql[0].should end_with("AS counted_rows /* page */")
      AnnotatePost.annotate("x").merge(AnnotatePost.optimizer_hints("h").annotate("y")).to_sql
        .should eq("SELECT /*+ h */ annotate_posts.id, annotate_posts.title FROM annotate_posts /* x */ /* y */")
    ensure
      CQL::Telemetry.unsubscribe("annotate-spec")
    end
    sqls.count(&.ends_with?("/* feed */")).should eq(3)
  end

  it "tags the SELECT update_all uses to find its rows, not the UPDATE" do
    3.times { |index| AnnotatePost.new("t#{index}").save! }
    sqls = [] of String
    CQL::Telemetry.subscribe("annotate-update") { |event| sqls << event.sql }
    begin
      AnnotatePost.order_by(id: :asc).limit(2).annotate("trim").update_all(title: "x").should eq(2)
    ensure
      CQL::Telemetry.unsubscribe("annotate-update")
    end
    selects = sqls.select(&.starts_with?("SELECT"))
    selects.should_not be_empty
    selects.all?(&.ends_with?("/* trim */")).should be_true
    sqls.find!(&.starts_with?("UPDATE")).should_not contain("trim")
  end
end
