require "../spec_helper"

PolymorphicDB = CQL::Schema.define(:polymorphic_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("polymorphic.db")) do
  table :pm_posts do
    primary :id, Int64, auto_increment: true
    text :title
  end

  table :pm_photos do
    primary :id, Int64, auto_increment: true
    text :url
  end

  table :pm_comments do
    primary :id, Int64, auto_increment: true
    text :body
    references :commentable, polymorphic: true, null: true
  end

  table :pm_images do
    primary :id, Int64, auto_increment: true
    text :path
    bigint :owner_id, null: true
    text :owner_kind, null: true
  end
end

class PmPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: PolymorphicDB, table: :pm_posts

  property title : String = ""
  has_many :pm_comments, PmComment, as: :commentable
  has_one :pm_image, PmImage, as: :owner, foreign_type: :owner_kind
  has_one :pm_badge, PmImage, as: :owner, foreign_type: :owner_kind, dependent: :nullify
  has_one :pm_row, PmImageRow, as: :owner, foreign_type: :owner_kind, dependent: :nullify
  has_many :pm_rows, PmImageRow, as: :owner, foreign_type: :owner_kind

  def initialize(@title = "")
  end
end

class PmPhoto
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: PolymorphicDB, table: :pm_photos

  property url : String = ""
  has_many :pm_comments, PmComment, as: :commentable, dependent: :destroy
  has_many :pm_notes, PmComment, as: :commentable, dependent: :delete_all
  has_one :pm_cover, PmImage, as: :owner, foreign_type: :owner_kind, dependent: :delete

  def self.polymorphic_name : String
    "Photo"
  end

  def initialize(@url = "")
  end
end

class PmComment
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: PolymorphicDB, table: :pm_comments

  property body : String = ""
  property commentable_id : Int64? = nil
  property commentable_type : String? = nil
  belongs_to :commentable, polymorphic: [PmPost, PmPhoto]

  def initialize(@body = "", @commentable_id = nil, @commentable_type = nil)
  end
end

class PmImage
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: PolymorphicDB, table: :pm_images

  property path : String = ""
  property owner_id : Int64? = nil
  property owner_kind : String? = nil
  belongs_to :owner, polymorphic: {PmPost, PmPhoto}, foreign_type: :owner_kind

  def initialize(@path = "")
  end
end

# A struct record is passed by copy: the association must write the columns on the record it saves.
struct PmImageRow
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: PolymorphicDB, table: :pm_images

  property path : String = ""
  property owner_id : Int64? = nil
  property owner_kind : String? = nil
  belongs_to :owner, polymorphic: [PmPost], foreign_type: :owner_kind

  def initialize(@path = "")
  end
end

module PmBlog
  class Post
    include CQL::ActiveRecord::Model(Int64)
    db_context schema: PolymorphicDB, table: :pm_posts

    property title : String = ""
    has_many :notes, Note, as: :commentable

    def initialize(@title = "")
    end
  end

  class Note
    include CQL::ActiveRecord::Model(Int64)
    db_context schema: PolymorphicDB, table: :pm_comments

    property body : String = ""
    property commentable_id : Int64? = nil
    property commentable_type : String? = nil
    belongs_to :commentable, polymorphic: [Post, ::PmPhoto]

    def initialize(@body = "")
    end
  end
end

# A post and a photo with the same id, each with one comment: every write through one owner must leave the other's alone.
private def twins : {PmPost, PmPhoto}
  post = PmPost.new("Hello").tap(&.save!)
  photo = PmPhoto.new("cat.png").tap(&.save!)
  photo.id.should eq(post.id)
  comment("on the post", on: post)
  comment("on the photo", on: photo)
  {post, photo}
end

private def bodies_of(owner_type : String) : Array(String)
  PmComment.query.where(commentable_type: owner_type).order_by(id: :asc).map(&.body)
end

private def comment(body : String, on target : PmPost | PmPhoto) : PmComment
  PmComment.new(body).tap do |record|
    record.commentable = target
    record.save!
  end
end

describe "polymorphic associations" do
  before_each do
    {% for table in %w[pm_posts pm_photos pm_comments pm_images] %}
      PolymorphicDB.{{ table.id }}.create!
    {% end %}
  end

  after_each do
    {% for table in %w[pm_posts pm_photos pm_comments pm_images] %}
      PolymorphicDB.{{ table.id }}.drop!
    {% end %}
  end

  it "reads and writes a belongs_to over several models" do
    post = PmPost.new("Hello").tap(&.save!)
    photo = PmPhoto.new("cat.png").tap(&.save!)

    on_post = comment("nice", on: post)
    on_post.commentable_id.should eq(post.id)
    on_post.commentable_type.should eq("PmPost")
    on_photo = comment("cute", on: photo)
    on_photo.commentable_type.should eq("Photo")

    PmComment.find!(on_post.id!).commentable.should eq(post)
    read = PmComment.find!(on_photo.id!).commentable
    read.should be_a(PmPhoto)
    read.as(PmPhoto).url.should eq("cat.png")

    on_post.commentable = nil
    on_post.commentable_id.should be_nil
    on_post.commentable_type.should be_nil
    on_post.commentable.should be_nil
    PmComment.new("loose").commentable.should be_nil
  end

  it "refuses an unsaved record and a type it does not list" do
    expect_raises(CQL::ActiveRecord::Relations::BaseRelation::UnsavedRecord) do
      PmComment.new("x").commentable = PmPost.new("draft")
    end

    stray = PmComment.new("x", 1_i64, "Video").tap(&.save!)
    expect_raises(CQL::ActiveRecord::Relations::BaseRelation::InvalidAssociation, %(PmComment#commentable_type is "Video", which names none of the models `commentable` lists: PmPost, PmPhoto)) do
      PmComment.find!(stray.id!).commentable
    end
    expect_raises(CQL::ActiveRecord::Relations::BaseRelation::InvalidAssociation, "Video") do
      PmComment.query.preload(:commentable).to_a
    end
  end

  it "keeps the record it read only while both columns stay the same" do
    post = PmPost.new("Hello").tap(&.save!)
    photo = PmPhoto.new("cat.png").tap(&.save!)
    record = PmComment.find!(comment("nice", on: post).id!)

    count_queries { 2.times { record.commentable } }.size.should eq(1)
    record.commentable_loaded?.should be_true
    record.commentable_type = "Photo"
    record.commentable_id = photo.id
    record.commentable.should be_a(PmPhoto)
    record.reload!
    record.commentable_loaded?.should be_false
    record.commentable.should eq(post)
  end

  it "preloads with one statement per model the records name" do
    post = PmPost.new("Hello").tap(&.save!)
    photo = PmPhoto.new("cat.png").tap(&.save!)
    comment("a", on: post)
    comment("b", on: photo)
    comment("c", on: post)
    PmComment.new("loose").save!

    comments = [] of PmComment
    statements = count_queries { comments = PmComment.query.preload(:commentable).order_by(id: :asc).to_a }
    statements.size.should eq(3)
    count_queries { comments.map(&.commentable) }.should be_empty
    comments.map(&.commentable.try(&.id)).should eq([post.id, photo.id, post.id, nil])
    comments[1].commentable.should be_a(PmPhoto)
  end

  it "reads, writes and clears a has_many over the id and type columns" do
    post = PmPost.new("Hello").tap(&.save!)
    photo = PmPhoto.new("cat.png").tap(&.save!)
    photo.id.should eq(post.id)
    comment("on the post", on: post)
    comment("on the photo", on: photo)

    post.pm_comments.map(&.body).should eq(["on the post"])
    post.pm_comments_count.should eq(1)
    created = post.pm_comments.create(body: "more")
    created.commentable_type.should eq("PmPost")
    post.pm_comments.build(body: "draft").commentable_type.should eq("PmPost")
    post.create_pm_comments([PmComment.new("batch")]).first.commentable_type.should eq("PmPost")
    post.insert_pm_comments_all([{body: "bulk"}]).should eq(1)
    post.reload_pm_comments.map(&.body).sort!.should eq(["batch", "bulk", "more", "on the post"])
    photo.pm_comments.map(&.body).should eq(["on the photo"])

    post.pm_comments.nullify_all.should eq(4)
    PmComment.query.where(commentable_id: nil, commentable_type: nil).count.should eq(4)
    photo.pm_comments.size.should eq(1)
  end

  it "applies dependent: to the owner's records only" do
    post = PmPost.new("Hello").tap(&.save!)
    photo = PmPhoto.new("cat.png").tap(&.save!)
    comment("on the post", on: post)
    comment("on the photo", on: photo)

    photo.delete!
    PmComment.query.order_by(id: :asc).map(&.body).should eq(["on the post"])
  end

  it "reads and writes a has_one over custom columns" do
    post = PmPost.new("Hello").tap(&.save!)
    other = PmImage.new("other.png").tap { |image| image.owner_id = post.id; image.owner_kind = "Else"; image.save! }

    post.pm_image.should be_nil
    image = post.create_pm_image(path: "cover.png")
    image.owner_kind.should eq("PmPost")
    PmPost.find!(post.id!).pm_image.try(&.path).should eq("cover.png")
    image.owner.should eq(post)

    post.clear_pm_image.should be_true
    PmImage.find!(image.id!).owner_kind.should be_nil
    PmImage.find!(other.id!).owner_kind.should eq("Else")
    PmPost.query.preload(:pm_image).first!.pm_image.should be_nil
  end

  it "preloads a has_many over the type column" do
    post = PmPost.new("Hello").tap(&.save!)
    photo = PmPhoto.new("cat.png").tap(&.save!)
    comment("on the post", on: post)
    comment("on the photo", on: photo)

    posts = PmPost.query.preload(:pm_comments).to_a
    posts.first.pm_comments.map(&.body).should eq(["on the post"])
  end

  it "finds models named from the owner's namespace and stores their full name" do
    post = PmBlog::Post.new("Namespaced").tap(&.save!)
    note = post.notes.create(body: "hi")
    note.commentable_type.should eq("PmBlog::Post")
    PmBlog::Note.find!(note.id!).commentable.should eq(post)
    PmBlog::Post.query.preload(:notes).first!.notes.map(&.body).should eq(["hi"])
  end

  it "joins a has_many on both columns and refuses to join a polymorphic belongs_to" do
    post = PmPost.new("Hello").tap(&.save!)
    lonely = PmPost.new("Lonely").tap(&.save!)
    photo = PmPhoto.new("cat.png").tap(&.save!)
    comment("on the photo", on: photo)
    comment("on the post", on: post)
    PmComment.new("x", lonely.id, "Photo").save!

    PmPost.joins(:pm_comments).order_by(id: :asc).map(&.title).should eq(["Hello"])
    PmPost.query.where.missing(:pm_comments).map(&.title).should eq(["Lonely"])
    expect_raises(ArgumentError, "PmComment's :commentable is polymorphic") { PmComment.joins(:commentable) }
  end

  it "keeps each owner's has_many writes to its own rows" do
    post, photo = twins

    photo.pm_comments.map(&.body).should eq(["on the photo"])
    photo.pm_comments_count.should eq(1)
    photo.pm_comments << PmComment.new("pushed")
    photo.pm_comments.create(PmComment.new("created"))
    photo.pm_comments.concat([PmComment.new("concat")])
    photo.insert_pm_comments_all([{body: "bulk"}])
    bodies_of("Photo").should eq(["on the photo", "pushed", "created", "concat", "bulk"])
    bodies_of("PmPost").should eq(["on the post"])

    moved = PmComment.new("moved").tap(&.save!)
    photo.pm_comments.create(moved).commentable_type.should eq("Photo")
    photo.pm_comments.remove([moved])
    PmComment.find!(moved.id!).commentable_type.should be_nil

    on_post = PmComment.query.where(commentable_type: "PmPost").first!
    photo.pm_comments.delete(on_post.id!).should be_false
    photo.pm_comments.delete(PmComment.query.where(body: "pushed").first!).should be_true
    photo.reload_pm_comments.ids = [moved.id!]
    PmComment.find!(moved.id!).commentable_type.should eq("Photo")
    photo.pm_comments.delete_all.should eq(5)
    bodies_of("PmPost").should eq(["on the post"])
    post.pm_comments.size.should eq(1)
  end

  it "clears and deletes only the owner's rows with each dependent strategy" do
    post, photo = twins
    photo.pm_notes.clear
    bodies_of("PmPost").should eq(["on the post"])
    bodies_of("Photo").should be_empty

    comment("again", on: photo)
    photo.pm_comments.clear
    bodies_of("PmPost").should eq(["on the post"])
    post.pm_comments.clear
    PmComment.query.where(commentable_type: nil).count.should eq(1)
  end

  it "keeps each owner's has_one writes to its own row" do
    post, photo = twins
    post_image = post.create_pm_image(path: "post.png")
    photo_image = photo.create_pm_cover(path: "photo.png")
    photo_image.owner_kind.should eq("Photo")
    photo_image.owner.should be_a(PmPhoto)

    replacement = PmImage.new("new.png").tap(&.save!)
    photo.pm_cover = replacement
    PmImage.find!(replacement.id!).owner_kind.should eq("Photo")
    PmImage.find!(photo_image.id!).owner_kind.should be_nil
    PmImage.find!(post_image.id!).owner_kind.should eq("PmPost")

    photo.delete_pm_cover.should be_true
    PmImage.find?(replacement.id!).should be_nil
    PmImage.find!(post_image.id!).owner_kind.should eq("PmPost")

    post.pm_badge.try(&.path).should eq("post.png")
    post.delete_pm_badge.should be_true
    PmImage.find!(post_image.id!).owner_kind.should be_nil
  end

  it "reads an owner with a renamed type through joins, preload and where.missing" do
    post, photo = twins
    lonely = PmPhoto.new("dog.png").tap(&.save!)
    PmComment.new("stray", lonely.id, "PmPost").save!

    PmPhoto.joins(:pm_comments).map(&.url).should eq(["cat.png"])
    PmPhoto.query.where.missing(:pm_comments).map(&.url).should eq(["dog.png"])
    PmPhoto.query.preload(:pm_comments).order_by(id: :asc).map(&.pm_comments.map(&.body)).should eq([["on the photo"], [] of String])
    post.pm_comments.map(&.body).should eq(["on the post"])
  end

  it "skips a stray type with no id when preloading, and refuses joins through a polymorphic step" do
    PmComment.new("half", nil, "Video").save!
    PmComment.query.preload(:commentable).first!.commentable.should be_nil
    expect_raises(ArgumentError, "PmComment's :commentable is polymorphic") { PmComment.joins(commentable: :pm_comments) }
  end

  it "writes both columns on a struct record it attaches and detaches" do
    post = PmPost.new("Hello").tap(&.save!)
    row = PmImageRow.new("row.png")
    row.save!
    post.pm_row = row
    stored = PmImageRow.find!(row.id!)
    stored.owner_id.should eq(post.id)
    stored.owner_kind.should eq("PmPost")
    post.reload_pm_row.try(&.path).should eq("row.png")

    post.clear_pm_row.should be_true
    PmImageRow.find!(row.id!).owner_kind.should be_nil
    post.create_pm_row(path: "built.png").owner_kind.should eq("PmPost")
  end

  it "writes both columns on struct records a has_many creates, pushes and concatenates" do
    post = PmPost.new("Hello").tap(&.save!)
    post.pm_rows.create(path: "created.png").owner_kind.should eq("PmPost")
    post.pm_rows << PmImageRow.new("pushed.png")
    post.pm_rows.concat([PmImageRow.new("concat.png")])
    PmImageRow.query.where(owner_id: post.id, owner_kind: "PmPost").order_by(id: :asc).map(&.path)
      .should eq(["created.png", "pushed.png", "concat.png"])
  end
end
