require "../spec_helper"

TouchDB = CQL::Schema.define(:touch_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("touch.db")) do
  table :tc_posts do
    primary :id, Int64, auto_increment: true
    text :title
    timestamp :updated_at, null: true
    timestamp :edited_at, null: true
    integer :tc_tallies_count, default: 0
  end

  table :tc_comments do
    primary :id, Int64, auto_increment: true
    text :body
    bigint :tc_post_id, null: true
  end

  table :tc_notes do
    primary :id, Int64, auto_increment: true
    bigint :tc_post_id, null: true
    timestamp :deleted_at, null: true
  end

  table :tc_tasks do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :tc_post_id, null: true
  end

  table :tc_tallies do
    primary :id, Int64, auto_increment: true
    bigint :tc_post_id, null: true
  end

  table :tc_votes do
    primary :id, Int64, auto_increment: true
    bigint :tc_post_id, null: true
  end
end

class TcPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TouchDB, table: :tc_posts

  property title : String = ""
  property updated_at : Time? = nil
  property edited_at : Time? = nil
  property tc_tallies_count : Int32 = 0
  has_many :tc_comments, TcComment

  def initialize(@title = "")
  end
end

class TcComment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TouchDB, table: :tc_comments

  property body : String = ""
  property tc_post_id : Int64? = nil
  belongs_to :tc_post, TcPost, touch: true

  def initialize(@body = "", @tc_post_id = nil)
  end
end

class TcNote
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context schema: TouchDB, table: :tc_notes

  property tc_post_id : Int64? = nil
  property deleted_at : Time? = nil
  belongs_to :tc_post, TcPost, touch: :edited_at

  def initialize(@tc_post_id = nil)
  end
end

class TcTask
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: TouchDB, table: :tc_tasks

  property title : String = ""
  property tc_post_id : Int64? = nil
  belongs_to :tc_post, TcPost, touch: true

  def initialize(@title = "", @tc_post_id = nil)
  end
end

# Counts and touches through the same key
class TcTally
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TouchDB, table: :tc_tallies

  property tc_post_id : Int64? = nil
  belongs_to :tc_post, TcPost, counter_cache: true, touch: true

  def initialize(@tc_post_id = nil)
  end
end

struct TcVote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: TouchDB, table: :tc_votes

  property tc_post_id : Int64? = nil
  belongs_to :tc_post, TcPost, touch: true

  def initialize(@tc_post_id = nil)
  end
end

private LONG_AGO = Time.utc(2000, 1, 1)

# A saved post whose `updated_at` and `edited_at` are long ago
private def old_post(title = "p") : TcPost
  post = TcPost.new(title).tap(&.save!)
  TcPost.touch_all([post.id!], :updated_at, :edited_at, time: LONG_AGO)
  post
end

private def updated_at(post : TcPost) : Time?
  TcPost.find!(post.id!).updated_at
end

private def touched?(post : TcPost) : Bool
  (updated_at(post) || LONG_AGO) > LONG_AGO
end

describe "belongs_to touch:" do
  before_each do
    {% for table in %w[tc_posts tc_comments tc_notes tc_tasks tc_tallies tc_votes] %}
      TouchDB.{{ table.id }}.create!
    {% end %}
  end

  after_each do
    {% for table in %w[tc_posts tc_comments tc_notes tc_tasks tc_tallies tc_votes] %}
      TouchDB.{{ table.id }}.drop!
    {% end %}
  end

  it "touches the parent when a child is created, saved and destroyed" do
    post = old_post
    comment = TcComment.new("a", post.id)
    comment.save!
    touched?(post).should be_true

    TcPost.touch_all([post.id!], time: LONG_AGO)
    comment.body = "b"
    comment.save!
    touched?(post).should be_true

    TcPost.touch_all([post.id!], time: LONG_AGO)
    comment.delete!
    touched?(post).should be_true
  end

  it "touches the old parent and the new one when the key moves" do
    first = old_post("first")
    second = old_post("second")
    comment = TcComment.new("a", first.id).tap(&.save!)
    TcPost.touch_all([first.id!, second.id!], time: LONG_AGO)

    comment.tc_post_id = second.id
    comment.save!
    touched?(first).should be_true
    touched?(second).should be_true
  end

  it "touches through Model.update!(id, ...) and the collection's writes" do
    first = old_post("first")
    second = old_post("second")
    comment = first.tc_comments.create(body: "a")
    touched?(first).should be_true

    TcPost.touch_all([first.id!], time: LONG_AGO)
    TcComment.update!(comment.id!, tc_post_id: second.id)
    touched?(first).should be_true
    touched?(second).should be_true

    TcPost.touch_all([first.id!, second.id!], time: LONG_AGO)
    second.tc_comments.delete_all
    touched?(second).should be_true
    touched?(first).should be_false
  end

  it "touches the named column only" do
    post = old_post
    note = TcNote.new(post.id).tap(&.save!)
    fresh = TcPost.find!(post.id!)
    (fresh.edited_at || LONG_AGO).should be > LONG_AGO
    fresh.updated_at.should eq LONG_AGO
  end

  it "touches when a soft-deletable child is deleted and restored" do
    post = old_post
    note = TcNote.new(post.id).tap(&.save!)

    TcPost.touch_all([post.id!], :edited_at, time: LONG_AGO)
    note.delete!
    (TcPost.find!(post.id!).edited_at || LONG_AGO).should be > LONG_AGO

    TcPost.touch_all([post.id!], :edited_at, time: LONG_AGO)
    note.restore!.should be_true
    (TcPost.find!(post.id!).edited_at || LONG_AGO).should be > LONG_AGO
  end

  it "touches on a dirty-tracked save that does not write the key, and not on one that writes nothing" do
    post = old_post
    task = TcTask.new("t", post.id).tap(&.save!)

    TcPost.touch_all([post.id!], time: LONG_AGO)
    task.save!
    touched?(post).should be_false

    task.title = "renamed"
    task.save!
    touched?(post).should be_true
  end

  it "counts and touches through the same key" do
    post = old_post
    TcTally.new(post.id).save!
    fresh = TcPost.find!(post.id!)
    fresh.tc_tallies_count.should eq 1
    touched?(post).should be_true
  end

  it "counts and touches when the shared key moves" do
    first = old_post("first")
    second = old_post("second")
    tally = TcTally.new(first.id).tap(&.save!)
    TcPost.touch_all([first.id!, second.id!], time: LONG_AGO)

    tally.tc_post_id = second.id
    tally.save!
    TcPost.find!(first.id!).tc_tallies_count.should eq 0
    TcPost.find!(second.id!).tc_tallies_count.should eq 1
    touched?(first).should be_true
    touched?(second).should be_true
  end

  it "touches from a struct model" do
    post = old_post
    vote = TcVote.new(post.id)
    vote.save!
    touched?(post).should be_true

    TcPost.touch_all([post.id!], time: LONG_AGO)
    vote.save!
    touched?(post).should be_true

    TcPost.touch_all([post.id!], time: LONG_AGO)
    vote.delete!
    touched?(post).should be_true
  end

  it "touches through Model.update!(id, hash) and rolls a touching update back" do
    post = old_post
    comment = TcComment.new("a", post.id).tap(&.save!)
    TcPost.touch_all([post.id!], time: LONG_AGO)

    TcComment.update!(comment.id!, {:body => "b".as(DB::Any)})
    touched?(post).should be_true

    TcPost.touch_all([post.id!], time: LONG_AGO)
    TouchDB.transaction do |tx|
      comment.body = "c"
      comment.save!
      tx.rollback
    end
    touched?(post).should be_false
  end

  it "rolls the touch back with the write" do
    post = old_post
    TouchDB.transaction do |tx|
      TcComment.new("a", post.id).save!
      tx.rollback
    end
    touched?(post).should be_false
  end

  it "does not touch from writes that load no record" do
    post = old_post
    TcComment.new("a", nil).save!
    TcComment.query.update_all({:tc_post_id => post.id.as(DB::Any)})
    touched?(post).should be_false
  end
end
