require "../spec_helper"

ManyLookupDB = CQL::Schema.define(:many_lookup_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("many_lookup.db")) do
  table :lookup_teams do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :lookup_players do
    primary :id, Int64, auto_increment: true
    text :name
    timestamp :deleted_at, null: true
  end

  table :lookup_rosters do
    primary :id, Int64, auto_increment: true
    bigint :lookup_team_id
    bigint :lookup_player_id
  end
end

class LookupPlayer
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context schema: ManyLookupDB, table: :lookup_players

  property name : String = ""
end

class LookupRoster
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ManyLookupDB, table: :lookup_rosters

  property lookup_team_id : Int64?
  property lookup_player_id : Int64?
end

class LookupTeam
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ManyLookupDB, table: :lookup_teams

  property name : String = ""

  many_to_many :players, LookupPlayer, join_through: :lookup_roster
end

# Deletes its players (soft-deletable) without callbacks when the team is deleted.
class ReleasingLookupTeam
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ManyLookupDB, table: :lookup_teams

  property name : String = ""

  many_to_many :players, LookupPlayer, join_through: LookupRoster, foreign_key: :lookup_team_id,
    association_foreign_key: :lookup_player_id, dependent: :delete_all
end

# A soft-deletable player that records whose destroy callbacks ran.
class AuditedLookupPlayer
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::SoftDeletable
  db_context schema: ManyLookupDB, table: :lookup_players

  class_property destroyed_names = [] of String

  property name : String = ""

  before_destroy :audit

  def audit
    self.class.destroyed_names << name
    true
  end
end

class AuditedReleasingLookupTeam
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ManyLookupDB, table: :lookup_teams

  property name : String = ""

  many_to_many :players, AuditedLookupPlayer, join_through: LookupRoster, foreign_key: :lookup_team_id,
    association_foreign_key: :lookup_player_id, dependent: :delete_all
end

describe "many_to_many lookups" do
  before_each do
    ManyLookupDB.lookup_teams.create!
    ManyLookupDB.lookup_players.create!
    ManyLookupDB.lookup_rosters.create!
  end

  after_each do
    ManyLookupDB.lookup_rosters.drop!
    ManyLookupDB.lookup_players.drop!
    ManyLookupDB.lookup_teams.drop!
  end

  it "skips soft-deleted targets in find, find_by and exists?" do
    team = LookupTeam.create!(name: "Reds")
    gone = LookupPlayer.create!(name: "Gone")
    team.players << gone
    gone.delete!

    team.players.find(name: "Gone").should be_empty
    team.players.find_by(name: "Gone").should be_nil
    team.players.exists?(name: "Gone").should be_false
  end

  it "associates a soft-deleted target with create(record) without inserting it again" do
    team = LookupTeam.create!(name: "Purples")
    gone = LookupPlayer.create!(name: "Gone")
    gone.delete!

    team.players.create(gone).should be(gone)

    LookupPlayer.with_deleted.count.should eq(1)
    LookupRoster.count.should eq(1)
  end

  it "associates a soft-deleted target with << without inserting it again" do
    team = LookupTeam.create!(name: "Greens")
    gone = LookupPlayer.create!(name: "Gone")
    gone.delete!

    team.players << gone

    LookupPlayer.with_deleted.count.should eq(1)
    LookupRoster.count.should eq(1)
  end

  it "keeps a soft-deleted target out of a loaded collection, as a reload would" do
    team = LookupTeam.create!(name: "Greys")
    gone = LookupPlayer.create!(name: "Gone")
    gone.delete!
    team.players.size.should eq(0)

    team.players << gone

    team.players.size.should eq(0)
  end

  it "returns a target once when it is associated twice" do
    team = LookupTeam.create!(name: "Blues")
    player = LookupPlayer.create!(name: "Twice")
    team.players.ids = [player.id!, player.id!]

    team.players.find(name: "Twice").map(&.id).should eq([player.id])
  end

  it "accepts array values" do
    team = LookupTeam.create!(name: "Greens")
    players = %w[A B C].map { |name| LookupPlayer.create!(name: name) }
    players.first(2).each { |player| team.players << player }

    team.players.find(id: players.map(&.id!)).map(&.name).sort!.should eq(["A", "B"])
  end

  it "soft deletes only the players not yet soft deleted with dependent: :delete_all" do
    team = LookupTeam.create!(name: "Golds")
    active = LookupPlayer.create!(name: "Active")
    gone = LookupPlayer.create!(name: "Gone")
    team.players << active
    team.players << gone
    long_ago = Time.utc(2020, 1, 1)
    LookupPlayer.update_by({:id => gone.id!.as(DB::Any)}, {:deleted_at => long_ago.as(DB::Any)})

    ReleasingLookupTeam.find!(team.id!).delete!.should be_true

    LookupPlayer.with_deleted.find!(active.id!).deleted?.should be_true
    LookupPlayer.with_deleted.find!(gone.id!).deleted_at.should eq(long_ago)
    LookupRoster.count.should eq(0)
  end

  it "runs destroy callbacks only for the players not yet soft deleted with dependent: :delete_all" do
    team = LookupTeam.create!(name: "Silvers")
    active = LookupPlayer.create!(name: "Active")
    gone = LookupPlayer.create!(name: "Gone")
    team.players << active
    team.players << gone
    gone.delete!
    AuditedLookupPlayer.destroyed_names.clear

    AuditedReleasingLookupTeam.find!(team.id!).delete!.should be_true

    AuditedLookupPlayer.destroyed_names.should eq(["Active"])
    LookupPlayer.with_deleted.find!(active.id!).deleted?.should be_true
  end

  it "hides a soft-deleted target from every read, as a preload does" do
    team = LookupTeam.create!(name: "Pinks")
    kept = LookupPlayer.create!(name: "Kept")
    gone = LookupPlayer.create!(name: "Gone")
    team.players.ids = [kept.id!, gone.id!]
    gone.delete!
    LookupTeam.preload(:players).to_a.first.players.map(&.name).should eq(["Kept"])

    unloaded = LookupTeam.find!(team.id!)
    unloaded.players_count.should eq(1)
    unloaded.players.count.should eq(1)
    unloaded.players_ids.should eq([kept.id!])
    unloaded.players_include?(gone).should be_false
    unloaded.players.where(name: "Gone").exists?.should be_false
    unloaded.players_loaded?.should be_false
    unloaded.players.map(&.name).should eq(["Kept"])

    kept.delete!
    LookupTeam.find!(team.id!).players_any?.should be_false
  end

  it "unlinks a soft-deleted target, whether or not the collection is loaded" do
    team = LookupTeam.create!(name: "Browns")
    first = LookupPlayer.create!(name: "First")
    second = LookupPlayer.create!(name: "Second")
    team.players.ids = [first.id!, second.id!]
    [first, second].each(&.delete!)

    team.remove_player(first).should be_true
    team.players.reload
    team.remove_player(second).should be_true
    LookupRoster.count.should eq(0)
  end

  describe "join rows that a load leaves out" do
    # A team with Kept linked twice, Other, and Gone, whose row was deleted behind the join row's back
    seed_roster = -> do
      team = LookupTeam.create!(name: "Whites")
      kept, other, gone = %w[Kept Other Gone].map { |name| LookupPlayer.create!(name: name) }
      team.players.ids = [kept.id!, other.id!, gone.id!]
      LookupRoster.create!(lookup_team_id: team.id, lookup_player_id: kept.id)
      LookupPlayer.force_delete!(gone.id!)
      {LookupTeam.find!(team.id!), kept, other, gone}
    end

    it "counts and lists the ids of the records a load returns, before it and after" do
      team, kept, other = seed_roster.call
      expected = [kept.id!, other.id!]

      team.players_count.should eq(2)
      team.players_ids.sort.should eq(expected)
      team.players.ids.sort.should eq(expected)
      team.players_loaded?.should be_false

      team.players.map(&.id!).sort!.should eq(expected)
      team.players_count.should eq(2)
      team.players_ids.sort.should eq(expected)
    end

    it "does not include a record whose row is gone, before a load and after" do
      team, kept, _, gone = seed_roster.call

      team.players_include?(gone).should be_false
      team.players_include?(kept).should be_true
      team.players_loaded?.should be_false

      team.players.reload
      team.players_include?(gone).should be_false
      team.players_include?(kept).should be_true
    end

    it "has none when every linked record is gone" do
      team = LookupTeam.create!(name: "Blacks")
      gone = LookupPlayer.create!(name: "Gone")
      team.players << gone
      LookupPlayer.force_delete!(gone.id!)

      team.players_any?.should be_false
      team.players_count.should eq(0)
      team.players_ids.should be_empty
    end

    it "answers each with one query" do
      team, kept = seed_roster.call

      count_queries { team.players_count }.size.should eq(1)
      count_queries { team.players_any? }.size.should eq(1)
      count_queries { team.players_ids }.size.should eq(1)
      count_queries { team.players_include?(kept) }.size.should eq(1)
    end
  end
end
