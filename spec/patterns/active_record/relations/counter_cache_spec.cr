require "../spec_helper"

CounterCacheDB = CQL::Schema.define(:counter_cache_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("counter_cache.db")) do
  table :cc_posts do
    primary :id, Int64, auto_increment: true
    text :title
    integer :cc_comments_count, default: 0
    integer :notes_count, default: 0
    integer :tasks_count, default: 0
    integer :votes_count, default: 0
  end

  table :cc_boards do
    primary :id, String, auto_increment: false
    integer :cc_tasks_count, default: 0
  end

  table :cc_tasks do
    primary :id, Int64, auto_increment: true
    text :title
    text :cc_board_id, null: true
    bigint :cc_post_id, null: true
  end

  table :cc_votes do
    primary :id, Int64, auto_increment: true
    bigint :cc_post_id, null: true
  end

  table :cc_comments do
    primary :id, Int64, auto_increment: true
    text :body
    bigint :cc_post_id, null: true
  end

  table :cc_notes do
    primary :id, Int64, auto_increment: true
    bigint :cc_post_id, null: true
    timestamp :deleted_at, null: true
  end
end

class CcPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CounterCacheDB, table: :cc_posts

  property title : String = ""
  property cc_comments_count : Int32 = 0
  property notes_count : Int32 = 0
  property tasks_count : Int32 = 0
  property votes_count : Int32 = 0
  has_many :cc_comments, CcComment

  def initialize(@title = "")
  end
end

class CcComment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CounterCacheDB, table: :cc_comments

  property body : String = ""
  property cc_post_id : Int64? = nil
  belongs_to :cc_post, CcPost, counter_cache: true # counts in cc_posts.cc_comments_count

  def initialize(@body = "", @cc_post_id = nil)
  end
end

class CcNote
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context schema: CounterCacheDB, table: :cc_notes

  property cc_post_id : Int64? = nil
  property deleted_at : Time? = nil
  belongs_to :cc_post, CcPost, counter_cache: :notes_count

  def initialize(@cc_post_id = nil)
  end
end

class CcBoard
  include CQL::ActiveRecord::Model(UUID)
  db_context schema: CounterCacheDB, table: :cc_boards

  property cc_tasks_count : Int32 = 0

  def initialize
  end
end

# Tracks changes, has a UUID key and counts in two parents
class CcTask
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: CounterCacheDB, table: :cc_tasks

  property title : String = ""
  property cc_board_id : UUID? = nil
  property cc_post_id : Int64? = nil
  belongs_to :cc_board, CcBoard, counter_cache: true
  belongs_to :cc_post, CcPost, counter_cache: :tasks_count

  def initialize(@title = "", @cc_board_id = nil, @cc_post_id = nil)
  end
end

struct CcVote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: CounterCacheDB, table: :cc_votes

  property cc_post_id : Int64? = nil
  belongs_to :cc_post, CcPost, counter_cache: :votes_count

  def initialize(@cc_post_id = nil)
  end
end

private def counts(post : CcPost) : {Int32, Int32}
  fresh = CcPost.find!(post.id!)
  {fresh.cc_comments_count, fresh.notes_count}
end

describe "counter caches" do
  before_each do
    {% for table in %w[cc_posts cc_comments cc_notes cc_boards cc_tasks cc_votes] %}
      CounterCacheDB.{{ table.id }}.create!
    {% end %}
  end

  after_each do
    {% for table in %w[cc_posts cc_comments cc_notes cc_boards cc_tasks cc_votes] %}
      CounterCacheDB.{{ table.id }}.drop!
    {% end %}
  end

  it "adds one when a child is created and subtracts one when it is destroyed" do
    post = CcPost.new("p").tap(&.save!)
    CcComment.new("a", post.id).save!
    post.cc_comments.create(body: "b")
    post.cc_comments << CcComment.new("c")
    counts(post).should eq({3, 0})

    CcComment.new("loose").save! # no parent: nothing counted
    CcComment.query.where(body: "a").first!.delete!
    counts(post).should eq({2, 0})
  end

  it "moves one from the old parent to the new when the key changes" do
    first = CcPost.new("first").tap(&.save!)
    second = CcPost.new("second").tap(&.save!)
    comment = CcComment.new("a", first.id).tap(&.save!)

    comment.cc_post = second
    comment.save!
    counts(first).should eq({0, 0})
    counts(second).should eq({1, 0})

    comment.cc_post_id = nil
    comment.save!
    counts(second).should eq({0, 0})

    comment.body = "edited"
    comment.save! # key unchanged: nothing moves
    counts(second).should eq({0, 0})
  end

  it "subtracts for each record a relation's delete_all destroys" do
    post = CcPost.new("p").tap(&.save!)
    3.times { |index| CcComment.new(index.to_s, post.id).save! }
    CcComment.query.where(body: ["0", "1"]).delete_all
    counts(post).should eq({1, 0})
    post.create_cc_comments([CcComment.new("x")])
    counts(post).should eq({2, 0})
  end

  it "never writes the count back from a parent loaded before it changed" do
    post = CcPost.new("p").tap(&.save!)
    stale = CcPost.find!(post.id!)
    CcComment.new("a", post.id).save!
    stale.title = "renamed"
    stale.save!
    counts(post).should eq({1, 0})
    CcPost.find!(post.id!).title.should eq("renamed")
  end

  it "leaves the count as it was when the write rolls back" do
    post = CcPost.new("p").tap(&.save!)
    CounterCacheDB.transaction do |tx|
      CcComment.new("a", post.id).save!
      tx.rollback
    end
    counts(post).should eq({0, 0})
  end

  it "counts a soft-deletable child while it is not deleted" do
    post = CcPost.new("p").tap(&.save!)
    note = CcNote.new(post.id).tap(&.save!)
    other = CcNote.new(post.id).tap(&.save!)
    counts(post).should eq({0, 2})

    note.delete!
    counts(post).should eq({0, 1})
    note.restore!
    counts(post).should eq({0, 2})

    note.delete!
    note.force_delete! # already subtracted when soft deleted
    counts(post).should eq({0, 1})
    other.force_delete!
    counts(post).should eq({0, 0})

    second = CcPost.new("second").tap(&.save!)
    note = CcNote.new(post.id).tap(&.save!)
    note.delete!
    note.cc_post_id = second.id
    note.save! # a deleted note counts nowhere: nothing moves
    {counts(post), counts(second)}.should eq({ {0, 0}, {0, 0} })
    note.restore!
    counts(second).should eq({0, 1})
  end

  it "counts a soft delete or a restore once when two copies of the child do it" do
    post = CcPost.new("p").tap(&.save!)
    2.times { CcNote.new(post.id).save! }
    note, copy = CcNote.query.first!, CcNote.query.first!

    note.delete!.should be_true
    copy.delete!.should be_false
    counts(post).should eq({0, 1})

    copy = CcNote.with_deleted.find!(note.id!)
    note.restore!.should be_true
    copy.restore!.should be_false
    counts(post).should eq({0, 2})
  end

  it "reads the column for <name>_count and counts again with reset_counters" do
    post = CcPost.new("p").tap(&.save!)
    2.times { |index| CcComment.new(index.to_s, post.id).save! }
    CcNote.new(post.id).save!
    loaded = CcPost.find!(post.id!)
    count_queries { loaded.cc_comments_count.should eq(2) }.should be_empty
    CcPost.query.where(cc_comments_count: 2).count.should eq(1)

    CcComment.query.update_all(cc_post_id: nil) # no callbacks: the count is left behind
    CcNote.query.update_all(deleted_at: Time.utc)
    counts(post).should eq({2, 1})
    CcPost.reset_counters(post.id!, :cc_comments_count, :notes_count)
    counts(post).should eq({0, 0})
    expect_raises(ArgumentError, /CcPost has no counter cache :title. Counter caches: cc_comments_count, notes_count/) do
      CcPost.reset_counters(post.id!, :title)
    end
  end

  it "moves one when update! changes the key, on the record and by id" do
    first = CcPost.new("first").tap(&.save!)
    second = CcPost.new("second").tap(&.save!)
    comment = CcComment.new("a", first.id).tap(&.save!)
    comment.update!(cc_post_id: second.id)
    {counts(first), counts(second)}.should eq({ {0, 0}, {1, 0} })
    CcComment.update!(comment.id!, cc_post_id: first.id)
    {counts(first), counts(second)}.should eq({ {1, 0}, {0, 0} })
    CcComment.update!(comment.id!, {:cc_post_id => second.id.as(DB::Any)})
    {counts(first), counts(second)}.should eq({ {0, 0}, {1, 0} })
  end

  it "subtracts one for a record a collection deletes" do
    post = CcPost.new("p").tap(&.save!)
    comment = post.cc_comments.create(body: "a")
    post.cc_comments.create(body: "b")
    post.cc_comments.delete(comment).should be_true
    counts(post).should eq({1, 0})
  end

  it "counts a change-tracking child with a UUID key in each of its parents" do
    board = CcBoard.new.tap(&.save!)
    other = CcBoard.new.tap(&.save!)
    post = CcPost.new("p").tap(&.save!)
    task = CcTask.new("t", board.id, post.id).tap(&.save!)
    CcBoard.find!(board.id!).cc_tasks_count.should eq(1)
    counts(post).should eq({0, 0})
    CcPost.find!(post.id!).tasks_count.should eq(1)

    3.times { |index| task.title = index.to_s; task.save! } # the key does not change
    CcBoard.find!(board.id!).cc_tasks_count.should eq(1)

    task.cc_board_id = other.id
    task.save!
    {CcBoard.find!(board.id!).cc_tasks_count, CcBoard.find!(other.id!).cc_tasks_count}.should eq({0, 1})
    task.delete!
    {CcBoard.find!(other.id!).cc_tasks_count, CcPost.find!(post.id!).tasks_count}.should eq({0, 0})
  end

  it "counts a struct child" do
    post = CcPost.new("p").tap(&.save!)
    other = CcPost.new("o").tap(&.save!)
    vote = CcVote.new(post.id)
    vote.save!
    CcPost.find!(post.id!).votes_count.should eq(1)
    vote.cc_post_id = other.id
    vote.save!
    {CcPost.find!(post.id!).votes_count, CcPost.find!(other.id!).votes_count}.should eq({0, 1})
    vote.delete!
    CcPost.find!(other.id!).votes_count.should eq(0)
  end
end
