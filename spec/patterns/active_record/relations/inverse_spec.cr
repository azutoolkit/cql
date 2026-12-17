require "../spec_helper"

InverseDB = CQL::Schema.define(:inverse_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("inverse.db")) do
  table :iv_users do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :iv_posts do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :iv_user_id, null: true
  end

  table :iv_profiles do
    primary :id, Int64, auto_increment: true
    text :bio
    bigint :iv_user_id, null: true
  end

  table :iv_teams do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :iv_members do
    primary :id, Int64, auto_increment: true
    bigint :iv_team_id, null: true
  end

  table :iv_items do
    primary :id, Int64, auto_increment: true
    bigint :owner_id, null: true
  end

  table :iv_notes do
    primary :id, Int64, auto_increment: true
    text :body
    references :notable, polymorphic: true, null: true
  end
end

class IvUser
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: InverseDB, table: :iv_users

  property name : String = ""
  has_many :iv_posts, IvPost # inverse found: IvPost#iv_user
  has_many :drafts, IvPost, foreign_key: :iv_user_id, inverse_of: false
  has_many :edited, IvEditedPost, foreign_key: :iv_user_id # two belongs_to fit: no inverse
  has_many :reviewed, IvEditedPost, foreign_key: :iv_user_id, inverse_of: :editor
  has_one :iv_profile, IvProfile
  has_many :iv_notes, IvNote, as: :notable
  has_many :named_notes, IvNote, as: :notable, inverse_of: :notable
  has_many :uncached, IvUncachedPost, foreign_key: :iv_user_id # its belongs_to keeps no record: no inverse

  def initialize(@name = "")
  end
end

class IvPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: InverseDB, table: :iv_posts

  property title : String = ""
  property iv_user_id : Int64? = nil
  belongs_to :iv_user, IvUser

  def initialize(@title = "", @iv_user_id = nil)
  end
end

class IvEditedPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: InverseDB, table: :iv_posts

  property title : String = ""
  property iv_user_id : Int64? = nil
  belongs_to :author, IvUser, :iv_user_id
  belongs_to :editor, IvUser, :iv_user_id
end

class IvProfile
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: InverseDB, table: :iv_profiles

  property bio : String = ""
  property iv_user_id : Int64? = nil
  belongs_to :iv_user, IvUser

  def initialize(@bio = "")
  end
end

class IvNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: InverseDB, table: :iv_notes

  property body : String = ""
  property notable_id : Int64? = nil
  property notable_type : String? = nil
  belongs_to :notable, polymorphic: [IvUser]

  def initialize(@body = "")
  end
end

class IvUncachedPost
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: InverseDB, table: :iv_posts

  property title : String = ""
  property iv_user_id : Int64? = nil
  belongs_to :iv_user, IvUser, cache: false
end

struct IvTeam
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: InverseDB, table: :iv_teams

  property name : String = ""
  has_many :iv_members, IvMember # a struct owner: no inverse

  def initialize(@name = "")
  end
end

class IvMember
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: InverseDB, table: :iv_members

  property iv_team_id : Int64? = nil
  belongs_to :iv_team, IvTeam

  def initialize(@iv_team_id = nil)
  end
end

module IvShop
  class Owner
    include CQL::ActiveRecord::Model(Int64)
    db_context schema: InverseDB, table: :iv_users

    property name : String = ""
    has_many :items, Item, foreign_key: :owner_id

    def initialize(@name = "")
    end
  end

  class Item
    include CQL::ActiveRecord::Model(Int64)
    db_context schema: InverseDB, table: :iv_items

    property owner_id : Int64? = nil
    belongs_to :owner, Owner

    def initialize(@owner_id = nil)
    end
  end
end

private def seeded : IvUser
  user = IvUser.new("Ada").tap(&.save!)
  IvPost.new("one", user.id).save!
  IvPost.new("two", user.id).save!
  IvProfile.new("hi").tap { |profile| profile.iv_user_id = user.id; profile.save! }
  user
end

describe "inverse associations" do
  before_each do
    {% for table in %w[iv_users iv_posts iv_profiles iv_notes iv_teams iv_members iv_items] %}
      InverseDB.{{ table.id }}.create!
    {% end %}
  end

  after_each do
    {% for table in %w[iv_users iv_posts iv_profiles iv_notes iv_teams iv_members iv_items] %}
      InverseDB.{{ table.id }}.drop!
    {% end %}
  end

  it "gives records a has_many loads their belongs_to back to the owner" do
    user = IvUser.find!(seeded.id!)
    posts = user.iv_posts.to_a
    count_queries { posts.each(&.iv_user) }.should be_empty
    posts.all?(&.iv_user.same?(user)).should be_true
    user.iv_posts.reload.first.iv_user.should be(user)
  end

  it "sets the owner on preloaded, built and created records" do
    seeded
    users = IvUser.query.preload(:iv_posts).to_a
    count_queries { users.first.iv_posts.each(&.iv_user) }.should be_empty
    users.first.iv_posts.first.iv_user.should be(users.first)

    user = users.first
    user.iv_posts.build(title: "draft").iv_user.should be(user)
    created = user.iv_posts.create(title: "three")
    count_queries { created.iv_user }.should be_empty
    pushed = IvPost.new("four")
    user.iv_posts << pushed
    user.iv_posts.to_a.last.iv_user.should be(user)
    user.create_iv_posts([IvPost.new("five")]).first.iv_user.should be(user)
  end

  it "sets the owner on the record a has_one reads, preloads and builds" do
    user = IvUser.find!(seeded.id!)
    profile = user.iv_profile.not_nil!
    count_queries { profile.iv_user }.should be_empty
    profile.iv_user.should be(user)
    IvUser.query.preload(:iv_profile).first!.tap { |loaded| loaded.iv_profile.not_nil!.iv_user.should be(loaded) }
    user.build_iv_profile(bio: "new").iv_user.should be(user)
  end

  it "sets the polymorphic belongs_to of an as: association" do
    user = IvUser.find!(seeded.id!)
    user.iv_notes.create(body: "hi")
    note = user.reload_iv_notes.first
    count_queries { note.notable }.should be_empty
    note.notable.should be(user)
    named = user.named_notes.first
    count_queries { named.notable }.should be_empty
    named.notable.should be(user)
  end

  it "finds no inverse when two belongs_to fit, uses the one named, and none with inverse_of: false" do
    user = IvUser.find!(seeded.id!)
    edited = user.edited.first
    count_queries { edited.author }.size.should eq(1)

    reviewed = user.reviewed.first
    count_queries { reviewed.editor }.should be_empty
    reviewed.editor.should be(user)
    count_queries { reviewed.author }.size.should eq(1)

    draft = user.drafts.first
    count_queries { draft.iv_user }.size.should eq(1)
    draft.iv_user.should_not be(user)
  end

  it "sets the owner on records find and find_by return, and the new owner when a record moves" do
    user = IvUser.find!(seeded.id!)
    found = user.iv_posts.find(title: "one").first
    count_queries { found.iv_user }.should be_empty
    found.iv_user.should be(user)
    two = user.iv_posts.find_by(title: "two").not_nil!
    two.iv_user.should be(user)

    other = IvUser.new("Bo").tap(&.save!)
    other.iv_posts << two
    count_queries { two.iv_user }.should be_empty
    two.iv_user.should be(other)
    IvPost.find!(two.id!).iv_user_id.should eq(other.id)
  end

  it "sets no inverse through a belongs_to with cache: false" do
    user = IvUser.find!(seeded.id!)
    post = user.uncached.first
    count_queries { post.iv_user }.size.should eq(1)
  end

  it "sets no inverse for a struct owner, whose copy would go stale" do
    team = IvTeam.new("old")
    team.save! # on the variable: tap would save a copy of the struct
    IvMember.new(team.id).save!
    member = team.iv_members.first
    team.name = "new"
    team.save!
    count_queries { member.iv_team }.size.should eq(1)
    member.iv_team.not_nil!.name.should eq("new")
  end

  it "finds the inverse between models in a module" do
    owner = IvShop::Owner.new("Cy").tap(&.save!)
    IvShop::Item.new(owner.id).save!
    item = owner.items.first
    count_queries { item.owner }.should be_empty
    item.owner.should be(owner)
  end
end
