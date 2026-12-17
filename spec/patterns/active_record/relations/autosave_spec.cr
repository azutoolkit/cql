require "../spec_helper"

AutosaveDB = CQL::Schema.define(:autosave_db, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("autosave.db")) do
  table :as_authors do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :as_books do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :as_author_id, null: true
    bigint :as_shelf_id, null: true
  end

  table :as_shelves do
    primary :id, Int64, auto_increment: true
    text :label
  end

  table :as_editions do
    primary :id, Int64, auto_increment: true
    bigint :as_book_id
  end

  table :as_users do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :as_profiles do
    primary :id, Int64, auto_increment: true
    text :bio
    bigint :as_user_id, null: true
  end

  table :as_libraries do
    primary :id, Int64, auto_increment: true
    text :name
  end

  table :as_volumes do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :as_library_id, null: true
  end

  table :as_labels do
    primary :id, Int64, auto_increment: true
    text :text
    bigint :as_library_id, null: true
  end

  table :as_notes do
    primary :id, Int64, auto_increment: true
    text :body
    references :notable, polymorphic: true, null: true
  end
end

class AsAuthor
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: AutosaveDB, table: :as_authors

  property name : String = ""
  validate :name, presence: true

  def initialize(@name = "")
  end
end

class AsBook
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AutosaveDB, table: :as_books

  # Nilable so a missing title reaches the database, which refuses it
  property title : String? = nil
  property as_author_id : Int64? = nil
  property as_shelf_id : Int64? = nil
  belongs_to :as_author, AsAuthor, autosave: true
  belongs_to :as_shelf, AsShelf, autosave: true

  def initialize(@title = nil)
  end
end

struct AsShelf
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AutosaveDB, table: :as_shelves

  property label : String = ""
  validate :label, presence: true

  def initialize(@label = "")
  end
end

class AsEdition
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AutosaveDB, table: :as_editions

  property as_book_id : Int64 = 0
  belongs_to :as_book, AsBook, optional: false, autosave: true

  def initialize
  end
end

class AsUser
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AutosaveDB, table: :as_users

  property name : String = ""
  has_one :as_profile, AsProfile, autosave: true

  def initialize(@name = "")
  end
end

class AsProfile
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: AutosaveDB, table: :as_profiles

  property bio : String = ""
  property as_user_id : Int64? = nil
  validate :bio, presence: true
  belongs_to :as_user, AsUser, autosave: true

  def initialize(@bio = "")
  end
end

class AsLibrary
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AutosaveDB, table: :as_libraries

  property name : String = ""
  has_many :as_volumes, AsVolume, autosave: true
  has_many :as_labels, AsLabel, autosave: true
  has_many :as_notes, AsNote, as: :notable, autosave: true

  def initialize(@name = "")
  end
end

class AsVolume
  include CQL::ActiveRecord::Model(Int64)
  include CQL::ActiveRecord::DirtyTracking
  db_context schema: AutosaveDB, table: :as_volumes

  property title : String = ""
  property as_library_id : Int64? = nil
  validate :title, presence: true
  belongs_to :as_library, AsLibrary, autosave: true

  def initialize(@title = "")
  end
end

struct AsLabel
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AutosaveDB, table: :as_labels

  property text : String = ""
  property as_library_id : Int64? = nil

  def initialize(@text = "")
  end
end

class AsNote
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AutosaveDB, table: :as_notes

  property body : String = ""
  property notable_id : Int64? = nil
  property notable_type : String? = nil
  belongs_to :notable, polymorphic: [AsLibrary]

  def initialize(@body = "")
  end
end

AUTOSAVE_TABLES = %w[as_authors as_books as_shelves as_editions as_users as_profiles as_libraries as_volumes as_labels as_notes]

describe "autosave" do
  before_each do
    {% for table in AUTOSAVE_TABLES %}
      AutosaveDB.{{ table.id }}.create!
    {% end %}
  end

  after_each do
    {% for table in AUTOSAVE_TABLES %}
      AutosaveDB.{{ table.id }}.drop!
    {% end %}
  end

  describe "belongs_to" do
    it "saves a new parent before the record and writes its id" do
      book = AsBook.new("Dune")
      book.as_author = AsAuthor.new("Frank")
      book.as_author_id.should be_nil
      book.save!

      author = AsAuthor.find_by!(name: "Frank")
      book.as_author_id.should eq author.id
      AsBook.find!(book.id!).as_author_id.should eq author.id
      book.as_author.try(&.persisted?).should be_true
    end

    it "saves changes to the parent it holds" do
      author = AsAuthor.new("Frank").tap(&.save!)
      book = AsBook.new("Dune")
      book.as_author = author
      author.name = "Frank Herbert"
      book.save!
      AsAuthor.find!(author.id!).name.should eq "Frank Herbert"
    end

    it "stops the save when the parent is not valid" do
      book = AsBook.new("Dune")
      book.as_author = AsAuthor.new("")
      book.save.should be_false
      book.errors[:as_author].should eq ["as_author is invalid: name must be present"]
      AsAuthor.count.should eq 0
      AsBook.count.should eq 0
      expect_raises(CQL::RecordNotSaved) { book.save! }
    end

    it "rolls back a parent saved before another that is not saved" do
      book = AsBook.new("Dune")
      book.as_author = AsAuthor.new("Frank")
      book.as_shelf = AsShelf.new("")
      book.save.should be_false
      book.errors[:as_shelf].should eq ["as_shelf is invalid: label must be present"]
      AsAuthor.count.should eq 0
      AsBook.count.should eq 0
    end

    it "rolls back to its savepoint inside a transaction that goes on" do
      AutosaveDB.transaction do
        AsAuthor.new("Kept").save!
        book = AsBook.new("Dune")
        book.as_author = AsAuthor.new("")
        book.save.should be_false
        AsBook.new("After").save!
      end
      AsAuthor.all.map(&.name).should eq ["Kept"]
      AsBook.all.map(&.title).should eq ["After"]
    end

    it "saves a new parent that replaces the one of a saved record" do
      book = AsBook.new("Dune")
      book.as_author = AsAuthor.new("First")
      book.save!
      book.as_author = AsAuthor.new("Second")
      book.save!
      AsBook.find!(book.id!).as_author_id.should eq AsAuthor.find_by!(name: "Second").id
    end

    it "keeps a key set by hand after the parent was held" do
      held = AsAuthor.new("Held").tap(&.save!)
      other = AsAuthor.new("Other").tap(&.save!)
      book = AsBook.new("Dune")
      book.as_author = held
      held.name = "Changed"
      book.as_author_id = other.id
      book.save!
      AsBook.find!(book.id!).as_author_id.should eq other.id
      AsAuthor.find!(held.id!).name.should eq "Held"
    end

    it "writes the key of a held parent that was saved by hand" do
      author = AsAuthor.new("Frank")
      book = AsBook.new("Dune")
      book.as_author = author
      author.save!
      book.save!
      AsBook.find!(book.id!).as_author_id.should eq author.id
    end

    it "puts a struct parent back when the record's write fails" do
      book = AsBook.new(nil)
      book.as_shelf = AsShelf.new("Fiction")
      expect_raises(CQL::NotNullViolation) { book.save }
      book.as_shelf.try(&.new_record?).should be_true
      book.as_shelf_id.should be_nil
      AsShelf.count.should eq 0

      book.title = "Dune"
      book.save!
      AsBook.find!(book.id!).as_shelf_id.should eq AsShelf.find_by!(label: "Fiction").id
    end

    it "puts a struct parent back when an outer transaction rolls the save back" do
      book = AsBook.new("Dune")
      book.as_shelf = AsShelf.new("Fiction")
      AutosaveDB.transaction do
        book.save!
        raise DB::Rollback.new
      end
      book.as_shelf.try(&.new_record?).should be_true
      book.as_shelf_id.should be_nil
      AsShelf.count.should eq 0
    end

    it "saves a struct parent and writes its id" do
      book = AsBook.new("Dune")
      book.as_shelf = AsShelf.new("Fiction")
      book.save!
      shelf = AsShelf.find_by!(label: "Fiction")
      AsBook.find!(book.id!).as_shelf_id.should eq shelf.id
      book.as_shelf.try(&.persisted?).should be_true
    end

    it "rolls the parent back when the record's write fails" do
      book = AsBook.new(nil)
      book.as_author = AsAuthor.new("Frank")
      expect_raises(CQL::NotNullViolation) { book.save }
      AsAuthor.count.should eq 0
    end
  end

  describe "belongs_to with optional: false" do
    it "saves a new parent and writes its id" do
      edition = AsEdition.new
      edition.as_book = AsBook.new("Dune")
      edition.save!
      AsEdition.find!(edition.id!).as_book_id.should eq AsBook.find_by!(title: "Dune").id
    end
  end

  describe "has_one" do
    it "refuses create_ on a new owner" do
      expect_raises(CQL::ActiveRecord::Relations::BaseRelation::UnsavedRecord) { AsUser.new("ann").create_as_profile(bio: "x") }
      AsProfile.count.should eq 0
    end

    it "saves a record built on a new owner after the owner" do
      user = AsUser.new("ann")
      profile = user.build_as_profile(bio: "hello")
      profile.new_record?.should be_true
      user.save!

      saved = AsProfile.find_by!(bio: "hello")
      saved.as_user_id.should eq user.id
      user.as_profile.try(&.persisted?).should be_true
    end

    it "saves a record assigned to a new owner" do
      user = AsUser.new("ann")
      user.as_profile = AsProfile.new("hello")
      AsProfile.count.should eq 0
      user.save!
      AsProfile.find_by!(bio: "hello").as_user_id.should eq user.id
    end

    it "saves changes to the record it holds, and nothing when it has none" do
      user = AsUser.new("ann").tap(&.save!)
      AsProfile.new("hello").tap(&.as_user_id=(user.id)).save!
      loaded = AsUser.find!(user.id!)
      profile = loaded.as_profile.not_nil!

      count_queries(:update) { loaded.save! }.size.should eq 1
      profile.bio = "changed"
      count_queries(:update) { loaded.save! }.size.should eq 2
      AsProfile.find!(profile.id!).bio.should eq "changed"
      count_queries(:update) { loaded.save! }.size.should eq 1
    end

    it "stops the save when the record is not valid" do
      user = AsUser.new("ann")
      user.build_as_profile(bio: "")
      user.save.should be_false
      user.errors[:as_profile].should eq ["as_profile is invalid: bio must be present"]
      user.new_record?.should be_true
      AsUser.count.should eq 0
      AsProfile.count.should eq 0
    end

    it "saves the assigned record of a saved owner without saving the owner" do
      user = AsUser.new("ann").tap(&.save!)
      count_queries(:update) { user.as_profile = AsProfile.new("hello") }.size.should eq 0
      AsProfile.find_by!(bio: "hello").as_user_id.should eq user.id
    end

    it "keeps holding the earlier record when an assigned one is not saved" do
      user = AsUser.new("ann").tap(&.save!)
      user.as_profile = AsProfile.new("first")
      expect_raises(CQL::RecordInvalid) { user.as_profile = AsProfile.new("") }
      user.as_profile.try(&.bio).should eq "first"
      user.save!
    end

    it "lets go of a built record when another is assigned to a saved owner" do
      user = AsUser.new("ann").tap(&.save!)
      user.build_as_profile(bio: "draft")
      user.as_profile = AsProfile.new("kept")
      AsProfile.all.map(&.bio).should eq ["kept"]
    end

    it "saves each of two records that autosave each other once" do
      user = AsUser.new("ann")
      profile = user.build_as_profile(bio: "hello")
      profile.as_user.should be user

      user.save!
      AsUser.count.should eq 1
      AsProfile.count.should eq 1

      other = AsProfile.new("from the profile")
      other.as_user = AsUser.new("bob")
      other.save!
      AsUser.find_by!(name: "bob").id.should eq other.as_user_id
    end
  end

  describe "has_many" do
    it "saves the records built on a new owner after the owner" do
      library = AsLibrary.new("city")
      first = library.as_volumes.build(title: "Dune")
      library.as_volumes.build(title: "Emma")
      first.as_library_id.should be_nil
      library.as_volumes.built.size.should eq 2
      library.save!

      AsVolume.all.map { |volume| {volume.title, volume.as_library_id} }.sort_by!(&.[0]).should eq [{"Dune", library.id}, {"Emma", library.id}]
      first.persisted?.should be_true
      first.as_library_id.should eq library.id
      library.as_volumes.built.should be_empty
      library.as_volumes.map(&.title).sort!.should eq ["Dune", "Emma"]
    end

    it "reads nothing and writes nothing through the collection of a new owner" do
      library = AsLibrary.new("city")
      queries = count_queries do
        library.as_volumes.empty?.should be_true
        library.as_volumes.count.should eq 0
        library.as_volumes.exists?(title: "Dune").should be_false
        library.as_volumes.find(title: "Dune").should be_empty
        library.as_volumes.find_by(title: "Dune").should be_nil
        library.as_volumes.to_a.should be_empty
      end
      queries.should be_empty
      expect_raises(CQL::ActiveRecord::Relations::BaseRelation::UnsavedRecord) { library.as_volumes.create(title: "Dune") }
      expect_raises(CQL::ActiveRecord::Relations::BaseRelation::UnsavedRecord) { library.as_volumes << AsVolume.new("Dune") }
      AsVolume.count.should eq 0
    end

    it "reads the owner's records once the owner is saved without callbacks" do
      library = AsLibrary.new("city")
      library.as_volumes.to_a.should be_empty
      library.create!
      AsVolume.new("Dune").tap(&.as_library_id=(library.id)).save!
      library.as_volumes.map(&.title).should eq ["Dune"]
    end

    it "saves the records built on a saved owner when the owner is saved" do
      library = AsLibrary.new("city").tap(&.save!)
      library.as_volumes.build(title: "Dune")
      AsVolume.count.should eq 0
      library.save!
      AsVolume.find_by!(title: "Dune").as_library_id.should eq library.id
    end

    it "saves the loaded records that changed, and only those" do
      library = AsLibrary.new("city").tap(&.save!)
      {"Dune", "Emma"}.each { |title| AsVolume.new(title).tap(&.as_library_id=(library.id)).save! }
      loaded = AsLibrary.find!(library.id!)
      volumes = loaded.as_volumes.to_a

      count_queries(:update) { loaded.save! }.size.should eq 1
      volumes.first.title = "Dune Messiah"
      count_queries(:update) { loaded.save! }.size.should eq 2
      AsVolume.find!(volumes.first.id!).title.should eq "Dune Messiah"
    end

    it "stops the save when a built record is not valid, and keeps it built" do
      library = AsLibrary.new("city")
      library.as_volumes.build(title: "Dune")
      bad = library.as_volumes.build(title: "")
      library.save.should be_false

      library.errors[:as_volumes].should eq ["as_volumes is invalid: title must be present"]
      library.new_record?.should be_true
      AsLibrary.count.should eq 0
      AsVolume.count.should eq 0
      library.as_volumes.built.size.should eq 2
      library.as_volumes.built.all?(&.new_record?).should be_true

      bad.title = "Emma"
      library.save!
      AsVolume.all.map(&.title).sort!.should eq ["Dune", "Emma"]
    end

    it "keeps the built records when an outer transaction rolls back" do
      library = AsLibrary.new("city")
      library.as_volumes.build(title: "Dune")
      AutosaveDB.transaction do
        library.save!
        raise DB::Rollback.new
      end

      AsVolume.count.should eq 0
      library.as_volumes.built.map(&.title).should eq ["Dune"]
      library.as_volumes.to_a.should be_empty
      library.save!
      AsVolume.find_by!(title: "Dune").as_library_id.should eq library.id
    end

    it "saves built struct records and keeps their ids" do
      library = AsLibrary.new("city")
      library.as_labels.build(text: "new")
      library.save!

      AsLabel.find_by!(text: "new").as_library_id.should eq library.id
      library.as_labels.map(&.id).should eq [AsLabel.find_by!(text: "new").id]
      library.as_labels.first.persisted?.should be_true
    end

    it "keeps a built struct record unsaved when an outer transaction rolls back" do
      library = AsLibrary.new("city")
      library.as_labels.build(text: "new")
      AutosaveDB.transaction do
        library.save!
        raise DB::Rollback.new
      end

      library.as_labels.built.map(&.new_record?).should eq [true]
      library.save!
      AsLabel.find_by!(text: "new").as_library_id.should eq library.id
    end

    it "writes the type column of a polymorphic collection" do
      library = AsLibrary.new("city")
      library.as_notes.build(body: "hello")
      library.save!

      note = AsNote.find_by!(body: "hello")
      {note.notable_id, note.notable_type}.should eq({library.id, "AsLibrary"})
    end

    it "saves a changed record of a preloaded collection" do
      library = AsLibrary.new("city").tap(&.save!)
      AsVolume.new("Dune").tap(&.as_library_id=(library.id)).save!
      loaded = AsLibrary.query.preload(:as_volumes).to_a.first
      loaded.as_volumes.first.title = "Emma"
      loaded.save!
      AsVolume.all.map(&.title).should eq ["Emma"]
    end

    it "saves the owner once when the records built autosave it back" do
      library = AsLibrary.new("city")
      volume = library.as_volumes.build(title: "Dune")
      volume.as_library.should be library

      count_queries(:insert) { library.save! }.size.should eq 2
      AsLibrary.count.should eq 1
      AsVolume.find_by!(title: "Dune").as_library_id.should eq library.id
    end

    it "saves the records built before the owner was created without callbacks" do
      library = AsLibrary.new("city")
      library.as_volumes.build(title: "Dune")
      library.create!
      library.as_volumes.built.size.should eq 1
      library.save!
      AsVolume.find_by!(title: "Dune").as_library_id.should eq library.id
    end

    it "lists a record built once after two saves in one transaction" do
      library = AsLibrary.new("city")
      library.as_volumes.to_a
      library.as_volumes.build(title: "Dune")
      AutosaveDB.transaction do
        library.save!
        library.save!
      end
      AsVolume.count.should eq 1
      library.as_volumes.map(&.title).should eq ["Dune"]
    end

    it "lists once a built record saved and loaded before the owner's save" do
      library = AsLibrary.new("city").tap(&.save!)
      note = library.as_notes.build(body: "hello")
      note.save!
      library.as_notes.to_a.size.should eq 1
      library.save!
      library.as_notes.size.should eq 1
    end

    it "keeps the records built across create_ and insert_all" do
      library = AsLibrary.new("city").tap(&.save!)
      library.as_volumes.build(title: "Dune")
      library.create_as_volumes([AsVolume.new("Emma")])
      library.insert_as_volumes_all([{title: "Odyssey"}])
      library.save!
      AsVolume.all.map(&.title).sort!.should eq ["Dune", "Emma", "Odyssey"]
    end

    it "counts no records for a new owner" do
      AsLibrary.new("city").as_volumes_count.should eq 0
    end
  end
end
