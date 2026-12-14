require "./spec_helper"

ConditionalDB = CQL::Schema.define(:conditional_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("conditional_rules.db")) do
  table :conditional_events do
    primary :id, Int64, auto_increment: true
    text :title
    text :summary, null: true
    text :slug, null: true
    integer :seats
    integer :booked
  end
end

# A concern defining a condition and a check, to show both are found outside the model class.
module ConditionalConcern
  def weekend? : Bool
    title.includes?("Weekend")
  end

  private def check_weekend
    errors.add(:title, "weekend events need seats", :weekend) if seats < 10
  end
end

class ConditionalEvent
  include CQL::ActiveRecord::Model(Int64)
  include ConditionalConcern
  db_context schema: ConditionalDB, table: :conditional_events

  property title : String = ""
  property summary : String? = nil
  property slug : String? = nil
  property seats : Int32 = 0
  property booked : Int32 = 0
  @[DB::Field(ignore: true)]
  property? published : Bool = false
  @[DB::Field(ignore: true)]
  property? frozen_seats : Bool = false
  @[DB::Field(ignore: true)]
  getter log = [] of String
  @[DB::Field(ignore: true)]
  property tags = [] of String
  @[DB::Field(ignore: true)]
  property venue : String? = nil

  validate :summary, presence: true, if: :published?
  validate :seats, gt: 0, unless: :draft_seats?
  validate :slug, match: /\A[a-z-]+\z/, allow_nil: true
  validate :title, size: 3..40, allow_blank: true
  validate_with :seats_cover_bookings
  validate_with :title_not_shouting, on: :create
  validate_with :seats_unchanged, if: :frozen_seats?
  validate :tags, size: 1..3, allow_blank: true
  validate :venue_name, presence: true, if: :venue?
  validate_with :check_weekend, if: :weekend?

  before_validation :log_create_validation, on: :create
  after_validation :log_update_validation, on: :update
  before_save :log_publish, if: :published?
  before_save :log_quiet, unless: :published?
  after_save :log_created, on: :create
  after_save :log_updated, on: :update
  before_create :log_creating, if: :published?

  def initialize(@title = "", @seats = 1)
  end

  # Raises without a venue: the rule reads it only when venue? says so.
  def venue_name : String
    venue.not_nil!
  end

  private def venue? : Bool
    !venue.nil?
  end

  private def log_update_validation
    @log << "validate:update"
  end

  private def draft_seats? : Bool
    !published? && seats == 0
  end

  private def seats_cover_bookings
    errors.add(:booked, "booked exceeds seats", :capacity) if booked > seats
  end

  private def title_not_shouting
    errors.add(:title, "title is shouting") if title.matches?(/[A-Z]/) && title == title.upcase
  end

  private def seats_unchanged
    errors.add(:seats, "seats are frozen") if seats != 10
  end

  private def log_create_validation
    @log << "validate:create"
  end

  private def log_publish
    @log << "publish"
  end

  private def log_quiet
    @log << "quiet"
  end

  private def log_created
    @log << "created"
  end

  private def log_updated
    @log << "updated"
  end

  private def log_creating
    @log << "creating"
  end
end

class ConditionalWorkshop < ConditionalEvent
  validate_with :check_workshop_title

  private def check_workshop_title
    errors.add(:title, "workshops need a title") if title.empty?
  end
end

struct ConditionalValue
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: ConditionalDB, table: :conditional_events

  property title : String = ""
  property seats : Int32 = 0
  property booked : Int32 = 0

  validate_with :seats_cover_bookings

  def initialize(@title = "", @seats = 0)
  end

  private def seats_cover_bookings
    errors.add(:booked, "booked exceeds seats") if booked > seats
  end
end

describe "conditional validations" do
  before_each { ConditionalDB.conditional_events.create! }
  after_each { ConditionalDB.conditional_events.drop! }

  it "runs a rule with if: only when its method says so" do
    event = ConditionalEvent.new("Meetup")
    event.valid?.should be_true
    event.published = true
    event.valid?.should be_false
    event.errors[:summary].should eq(["summary must be present"])
  end

  it "skips a rule with unless: when its method says so" do
    event = ConditionalEvent.new("Meetup", seats: 0)
    event.valid?.should be_true
    event.published = true
    event.summary = "Talks"
    event.valid?.should be_false
    event.errors[:seats].should eq(["seats must be greater than 0"])
  end

  it "skips a rule for nil with allow_nil: and for blank with allow_blank:" do
    event = ConditionalEvent.new("")
    event.valid?.should be_true
    event.title = "   "
    event.valid?.should be_true
    event.title = "ab"
    event.slug = "Bad Slug"
    event.valid?.should be_false
    event.errors.attribute_names.should eq([:slug, :title])
  end

  it "runs validate_with methods, with their on: and if:" do
    event = ConditionalEvent.new("MEETUP")
    event.booked = 3
    event.valid?.should be_false
    event.errors.messages.should eq(["booked exceeds seats", "title is shouting"])
    event.errors.details[:booked].should eq([{error: :capacity}])
    event.valid?(:update).should be_false
    event.errors.messages.should eq(["booked exceeds seats"])

    event.booked = 0
    event.title = "Meetup"
    event.frozen_seats = true
    event.valid?.should be_false
    event.errors[:seats].should eq(["seats are frozen"])
  end

  it "skips an empty collection with allow_blank: and reads a getter only when the rule runs" do
    event = ConditionalEvent.new("Meetup")
    event.valid?.should be_true # tags empty, venue nil: neither rule reads further
    event.tags = %w[a b c d]
    event.venue = ""
    event.valid?.should be_false
    event.errors.attribute_names.should eq([:tags, :venue_name])
  end

  it "finds a condition and a validate_with method defined in an included module" do
    event = ConditionalEvent.new("Weekend Fair", seats: 5)
    event.valid?.should be_false
    event.errors.added?(:title, :weekend).should be_true
  end

  it "runs a parent's rules, conditions and validate_with methods on a subclass, and its own" do
    workshop = ConditionalWorkshop.new("", seats: 0)
    workshop.booked = 1
    workshop.published = true
    workshop.valid?.should be_false
    workshop.errors.messages.should eq(["summary must be present", "seats must be greater than 0", "booked exceeds seats", "workshops need a title"])
    ConditionalEvent.new("").valid?.should be_true # the parent never runs the subclass's method
  end

  it "runs validate_with on a struct model" do
    value = ConditionalValue.new("Meetup", seats: 1)
    value.booked = 2
    value.valid?.should be_false
    value.errors[:booked].should eq(["booked exceeds seats"])
  end

  it "stops save on a validate_with error" do
    event = ConditionalEvent.new("Meetup")
    event.booked = 5
    event.save.should be_false
    ConditionalEvent.count.should eq(0)
    expect_raises(CQL::RecordInvalid, "booked exceeds seats") { event.save! }
  end
end

describe "conditional callbacks" do
  before_each { ConditionalDB.conditional_events.create! }
  after_each { ConditionalDB.conditional_events.drop! }

  it "runs a callback with if: or unless: by its method's answer" do
    quiet = ConditionalEvent.new("Meetup")
    quiet.save.should be_true
    quiet.log.should eq(["validate:create", "quiet", "created"])

    loud = ConditionalEvent.new("Launch")
    loud.published = true
    loud.summary = "Talks"
    loud.save.should be_true
    loud.log.should eq(["validate:create", "publish", "creating", "created"])
  end

  it "runs a callback with on: for that kind of save only" do
    event = ConditionalEvent.new("Meetup")
    event.save.should be_true
    event.log.clear
    event.title = "Meetup 2"
    event.save.should be_true
    event.log.should eq(["validate:update", "quiet", "updated"])
  end

  it "runs on: callbacks when run_callbacks gets no context" do
    event = ConditionalEvent.new("Meetup")
    event.run_callbacks(:after_save).should be_true
    event.log.should eq(["created", "updated"])
  end
end

describe "rule and callback options at compile time" do
  it "refuses options they do not take, conditions that are not method names, and unknown methods" do
    {
      %(validate :name, presence: true, if: "x")          => "`if:` for `:name` must name a method",
      %(validate :name, presence: true, if: :missing?)    => "`if: :missing?` for `:name` names no method",
      %(validate_with :missing)                           => "`validate_with :missing` names no method",
      %(validate_with :check, allow_nil: true)            => "takes on:, if: and unless:, not `allow_nil:`",
      %(validate :name, presence: true, allow_nil: "yes") => "`allow_nil:` for `:name` must be true or false",
      %(before_create :check, on: :create)                => "`before_create :check` takes if: and unless:, not `on:`",
      %(before_save :check, on: :publish)                 => "`on:` for `before_save :check` must be :create or :update",
      %(after_save :check, if: true)                      => "`if:` for `after_save :check` must name a method",
      %(around_create :check, on: :create)                => "`around_create :check` takes if: and unless:, not `on:`",
      %(around_save :check, on: :destroy)                 => "`on:` for `around_save :check` must be :create or :update",
      %(after_commit :check, on: :publish)                => "`on:` for `after_commit :check` must be :create, :update or :destroy",
      %(after_rollback :check, if: 1)                     => "`if:` for `after_rollback :check` must name a method",
    }.each do |line, message|
      source = <<-CRYSTAL
        require "./src/cql"
        require "sqlite3"

        SnipDB = CQL::Schema.define(:snippet, adapter: CQL::Adapter::SQLite, uri: "sqlite3://%3Amemory%3A") do
          table :snippets do
            primary :id, Int64
            column :name, String
          end
        end

        class Snippet
          include CQL::ActiveRecord::Model(Int64)
          db_context SnipDB, :snippets
          property name : String = ""
          def check; end
          #{line}
          def initialize; end
        end

        Snippet.new.valid?
        Snippet.new.save
        CRYSTAL
      success, _, error = Snippets.compile(source)
      success.should be_false
      error.should contain(message)
    end
  end
end
