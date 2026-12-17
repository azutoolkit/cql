require "./spec_helper"

NestDB = CQL::Schema.define(:nest_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("nested_joins.db")) do
  table :nest_authors do
    primary :id, Int64
    text :name
  end

  table :nest_profiles do
    primary :id, Int64
    bigint :nest_author_id
    text :country
  end

  table :nest_posts do
    primary :id, Int64
    bigint :nest_author_id
    text :title
  end

  table :nest_comments do
    primary :id, Int64
    bigint :nest_post_id
    text :body
  end

  table :nest_votes do
    primary :id, Int64
    bigint :nest_comment_id
  end
end

class NestVote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestDB, table: :nest_votes
  property nest_comment_id : Int64 = 0

  def initialize(@nest_comment_id = 0_i64)
  end
end

class NestComment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestDB, table: :nest_comments
  property nest_post_id : Int64 = 0
  property body : String = ""
  has_many :votes, NestVote, foreign_key: :nest_comment_id
  belongs_to :post, NestPost, :nest_post_id

  def initialize(@nest_post_id = 0_i64, @body = "")
  end
end

class NestPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestDB, table: :nest_posts
  property nest_author_id : Int64 = 0
  property title : String = ""
  has_many :comments, NestComment, foreign_key: :nest_post_id
  belongs_to :author, NestAuthor, :nest_author_id

  def initialize(@nest_author_id = 0_i64, @title = "")
  end
end

class NestProfile
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestDB, table: :nest_profiles
  property nest_author_id : Int64 = 0
  property country : String = ""

  def initialize(@nest_author_id = 0_i64, @country = "")
  end
end

class NestAuthor
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: NestDB, table: :nest_authors
  property name : String = ""
  has_many :posts, NestPost, foreign_key: :nest_author_id
  has_one :profile, NestProfile, foreign_key: :nest_author_id

  def initialize(@name = "")
  end
end

private def names(relation) : Array(String)
  relation.order_by(name: :asc).map(&.name).uniq!
end

describe "nested joins" do
  before_each do
    {% for table in %i[nest_authors nest_profiles nest_posts nest_comments nest_votes] %}
      NestDB.{{ table.id }}.create!
    {% end %}
    ada = NestAuthor.new("ada").tap(&.save!)
    bob = NestAuthor.new("bob").tap(&.save!)
    NestAuthor.new("cy").save!
    NestProfile.new(ada.id!, "UK").save!
    post = NestPost.new(ada.id!, "a1").tap(&.save!)
    NestPost.new(bob.id!, "b1").save!
    comment = NestComment.new(post.id!, "hi").tap(&.save!)
    NestVote.new(comment.id!).save!
  end

  after_each do
    {% for table in %i[nest_votes nest_comments nest_posts nest_profiles nest_authors] %}
      NestDB.{{ table.id }}.drop!
    {% end %}
  end

  it "joins each step on the previous step's table" do
    NestAuthor.joins(posts: :comments).to_sql.should end_with(
      "FROM nest_authors " \
      "INNER JOIN nest_posts ON nest_posts.nest_author_id = nest_authors.id " \
      "INNER JOIN nest_comments ON nest_comments.nest_post_id = nest_posts.id")
    names(NestAuthor.joins(posts: :comments)).should eq(["ada"])
  end

  it "joins a shared step once, and goes deeper through a named tuple" do
    relation = NestAuthor.joins(:profile, posts: [:comments, {comments: :votes}])
    sql = relation.to_sql
    sql.scan("JOIN nest_posts").size.should eq(1)
    sql.scan("JOIN nest_comments").size.should eq(1)
    sql.should contain("INNER JOIN nest_votes ON nest_votes.nest_comment_id = nest_comments.id")
    sql.should contain("INNER JOIN nest_profiles ON nest_profiles.nest_author_id = nest_authors.id")
    names(NestAuthor.joins(:profile, posts: {comments: :votes})).should eq(["ada"])
  end

  it "left joins every step, and chains with where on a joined table" do
    names(NestAuthor.left_joins(posts: :comments)).should eq(["ada", "bob", "cy"])
    NestAuthor.left_joins(posts: :comments).to_sql.should contain("LEFT JOIN nest_comments ON nest_comments.nest_post_id = nest_posts.id")
    names(NestAuthor.joins(posts: :comments).where("nest_comments.body = ?", "hi")).should eq(["ada"])
  end

  it "follows belongs_to steps, and takes several associations without nesting" do
    NestComment.joins(post: :author).to_sql.should end_with(
      "FROM nest_comments INNER JOIN nest_posts ON nest_posts.id = nest_comments.nest_post_id " \
      "INNER JOIN nest_authors ON nest_authors.id = nest_posts.nest_author_id")
    NestComment.joins(post: :author).where("nest_authors.name = ?", "ada").map(&.body).should eq(["hi"])
    names(NestAuthor.joins(:profile, :posts)).should eq(["ada"])
  end

  it "works on a relation, and update_all goes through the joins" do
    names(NestAuthor.where(name: ["ada", "bob"]).joins(posts: :comments)).should eq(["ada"])
    NestAuthor.joins(posts: :comments).update_all(name: "commented").should eq(1)
    names(NestAuthor.query).should eq(["bob", "commented", "cy"])
  end

  it "refuses a path that reaches a table already in the query, by this call or an earlier one, and an empty join" do
    expect_raises(ArgumentError, "Duplicate alias or table name 'nest_authors'") { NestAuthor.joins(posts: :author) }
    expect_raises(ArgumentError, "Duplicate alias or table name 'nest_posts'") { NestAuthor.joins(:posts).joins(posts: :comments) }
    expect_raises(ArgumentError, "at least one association") { NestAuthor.joins(posts: [] of Symbol) }
  end

  it "names the model and its associations for an unknown step" do
    expect_raises(ArgumentError, "NestPost has no association :likes. Associations: comments, author") do
      NestAuthor.joins(posts: :likes)
    end
  end
end
