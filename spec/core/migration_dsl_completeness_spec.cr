require "../spec_helper"

# Holds the migration DSL to its documentation: every verb has a sample here, every sample gets an answer
# from every dialect (SQL, or that dialect's unsupported-feature error), every change says whether it can be
# undone, and every verb is named in the reference page. A verb added without these fails the first example.
module MigrationDslSpec
  ADAPTERS = [CQL::Adapter::SQLite, CQL::Adapter::Postgres, CQL::Adapter::CockroachDB, CQL::Adapter::MySql]

  REFERENCE_PAGE = File.read(File.join(__DIR__, "../../docs/reference/api/migration-dsl.md"))

  # The reference page from the heading *from* to the heading *to*, so a verb counts as documented only in
  # its own section, not in the table builder's or among the deprecated names.
  def self.section(from : String, to : String) : String
    start = REFERENCE_PAGE.index("\n#{from}\n") || raise "no heading #{from} in the reference page"
    stop = REFERENCE_PAGE.index("\n#{to}\n", start) || raise "no heading #{to} after #{from}"
    REFERENCE_PAGE[start...stop]
  end

  ALTER_SECTION   = section("## `schema.alter`", "### Deprecated names")
  OBJECT_SECTION  = section("### Database objects", "## Schema methods used in migrations")
  CONTROL_SECTION = section("### Migration verbs", "### Database objects")

  # Public methods that are not changes.
  ALTER_PLUMBING     = %w[initialize statements inverse_statements undo_declaration to_sql outside_transaction?]
  MIGRATION_PLUMBING = %w[initialize schema up down output output= verbose? verbose= run_direction]

  # Macros: the compiler lists methods, not these, so a new macro verb must be added here by hand.
  MIGRATION_MACROS = %w[add_reference remove_reference create_join_table drop_join_table]

  # The verbs of the migration itself that are not table changes or database objects. The specs named
  # hold their behaviour; here they are checked against the code and the reference page.
  CONTROL = {
    "create_table"      => "migration_change_spec",
    "drop_table"        => "migration_change_spec",
    "change_table"      => "migration_change_spec",
    "create_join_table" => "references_spec",
    "drop_join_table"   => "remove_reference_spec",
    "add_reference"     => "references_spec",
    "remove_reference"  => "remove_reference_spec",
    "execute"           => "migration_change_spec",
    "reversible"        => "migration_change_spec",
    "revert"            => "migration_revert_spec",
    "say"               => "migration_output_spec",
    "announce"          => "migration_output_spec",
    "say_with_time"     => "migration_output_spec",
    "suppress_messages" => "migration_output_spec",
  }

  # Whether a rollback can undo the sample: it does, it needs more than the sample gives, or there is
  # nothing to undo.
  enum Undo
    Reverses
    Refuses
    Nothing
  end

  record AlterSample, undo : Undo, call : CQL::AlterTable -> Nil

  # The only changes a dialect answers with no SQL: SQLite keeps no comments, so a comment stays in the
  # declaration (the reference page says so, under "comment").
  SILENT = ["change_comment on SQLite", "change_table_comment on SQLite"]

  # One sample per change of a `change_table` block.
  ALTER = {
    "add_column"                   => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.add_column(:slug, String, null: true); nil }),
    "remove_column"                => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.remove_column(:legacy, Int32, null: true); nil }),
    "rename_column"                => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.rename_column(:name, :label); nil }),
    "change_column"                => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.change_column(:price, Int64, from: Int32); nil }),
    "rename_table"                 => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.rename_table(:dsl_things); nil }),
    "add_index"                    => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.add_index(:name, unique: true); nil }),
    "remove_index"                 => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.remove_index(:name); nil }),
    "rename_index"                 => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.rename_index(:idx_old, :idx_new); nil }),
    "add_foreign_key"              => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.add_foreign_key(:owner_id, references: :dsl_owners); nil }),
    "foreign_key"                  => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.foreign_key([:owner_id], :dsl_owners); nil }),
    "remove_foreign_key"           => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.remove_foreign_key(columns: :owner_id, references: :dsl_owners); nil }),
    "validate_foreign_key"         => AlterSample.new(:nothing, ->(t : CQL::AlterTable) { t.validate_foreign_key(columns: :owner_id); nil }),
    "add_check"                    => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.add_check("price > 0"); nil }),
    "remove_check"                 => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.remove_check("price > 0"); nil }),
    "validate_check"               => AlterSample.new(:nothing, ->(t : CQL::AlterTable) { t.validate_check("price > 0"); nil }),
    "add_unique"                   => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.add_unique([:name, :price]); nil }),
    "remove_unique"                => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.remove_unique([:name, :price]); nil }),
    "add_exclusion"                => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.add_exclusion("USING gist (price WITH =)"); nil }),
    "remove_exclusion"             => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.remove_exclusion("USING gist (price WITH =)"); nil }),
    "change_default"               => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.change_default(:price, from: 1, to: 5); nil }),
    "change_null"                  => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.change_null(:owner_id, false); nil }),
    "change_comment"               => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.change_comment(:name, "shown", from: nil); nil }),
    "change_table_comment"         => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.change_table_comment("things", from: nil); nil }),
    "add_timestamps"               => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.add_timestamps; nil }),
    "remove_timestamps"            => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.remove_timestamps; nil }),
    "add_reference_column"         => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.add_reference_column(:keeper_id, references: :dsl_owners); nil }),
    "remove_reference_column"      => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.remove_reference_column(:owner_id, references: :dsl_owners); nil }),
    "add_polymorphic_reference"    => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.add_polymorphic_reference(:subject_id, :subject_type); nil }),
    "remove_polymorphic_reference" => AlterSample.new(:reverses, ->(t : CQL::AlterTable) { t.remove_polymorphic_reference(:target_id, :target_type); nil }),
  }

  # The same verbs with less than a rollback needs.
  IRREVERSIBLE_ALTER = {
    "remove_column"        => ->(t : CQL::AlterTable) { t.remove_column(:legacy); nil },
    "change_column"        => ->(t : CQL::AlterTable) { t.change_column(:price, Int64); nil },
    "remove_index"         => ->(t : CQL::AlterTable) { t.remove_index(name: "idx_old"); nil },
    "remove_foreign_key"   => ->(t : CQL::AlterTable) { t.remove_foreign_key("fk_old"); nil },
    "remove_check"         => ->(t : CQL::AlterTable) { t.remove_check(name: "chk_old"); nil },
    "remove_unique"        => ->(t : CQL::AlterTable) { t.remove_unique(name: "uq_old"); nil },
    "remove_exclusion"     => ->(t : CQL::AlterTable) { t.remove_exclusion(name: "ex_old"); nil },
    "change_default"       => ->(t : CQL::AlterTable) { t.change_default(:price, to: 5); nil },
    "change_comment"       => ->(t : CQL::AlterTable) { t.change_comment(:name, "shown"); nil },
    "change_table_comment" => ->(t : CQL::AlterTable) { t.change_table_comment("things"); nil },
  }

  # Collects the node each database-object verb builds, instead of running it.
  class Objects
    include CQL::DatabaseObjects

    getter actions : Array(Expression::DatabaseAction) = [] of Expression::DatabaseAction

    private def database_change(action : Expression::DatabaseAction) : Nil
      @actions << action
    end
  end

  record ObjectSample, undo : Undo, call : Objects -> Nil

  OBJECTS = {
    "create_view"               => ObjectSample.new(:reverses, ->(o : Objects) { o.create_view(:active, "SELECT 1") }),
    "drop_view"                 => ObjectSample.new(:reverses, ->(o : Objects) { o.drop_view(:active, "SELECT 1") }),
    "create_materialized_view"  => ObjectSample.new(:reverses, ->(o : Objects) { o.create_materialized_view(:totals, "SELECT 1") }),
    "refresh_materialized_view" => ObjectSample.new(:nothing, ->(o : Objects) { o.refresh_materialized_view(:totals) }),
    "drop_materialized_view"    => ObjectSample.new(:reverses, ->(o : Objects) { o.drop_materialized_view(:totals, "SELECT 1") }),
    "create_enum"               => ObjectSample.new(:reverses, ->(o : Objects) { o.create_enum(:mood, %w[sad happy]) }),
    "drop_enum"                 => ObjectSample.new(:reverses, ->(o : Objects) { o.drop_enum(:mood, %w[sad happy]) }),
    "add_enum_value"            => ObjectSample.new(:refuses, ->(o : Objects) { o.add_enum_value(:mood, "fine") }),
    "rename_enum_value"         => ObjectSample.new(:reverses, ->(o : Objects) { o.rename_enum_value(:mood, from: "sad", to: "low") }),
    "enable_extension"          => ObjectSample.new(:reverses, ->(o : Objects) { o.enable_extension("pgcrypto") }),
    "disable_extension"         => ObjectSample.new(:reverses, ->(o : Objects) { o.disable_extension("pgcrypto") }),
    "create_schema"             => ObjectSample.new(:reverses, ->(o : Objects) { o.create_schema(:audit) }),
    "drop_schema"               => ObjectSample.new(:reverses, ->(o : Objects) { o.drop_schema(:audit) }),
  }

  IRREVERSIBLE_OBJECTS = {
    "create_view"            => ->(o : Objects) { o.create_view(:active, "SELECT 1", or_replace: true) },
    "drop_view"              => ->(o : Objects) { o.drop_view(:active) },
    "drop_materialized_view" => ->(o : Objects) { o.drop_materialized_view(:totals) },
    "drop_enum"              => ->(o : Objects) { o.drop_enum(:mood) },
  }

  # A schema that never needs its database: SQL is only generated.
  def self.schema(adapter : CQL::Adapter) : CQL::Schema
    name = :"dsl_completeness_#{adapter.to_s.underscore}"
    schema = case adapter
             in .sq_lite?
               CQL::Schema.new(name, "sqlite3://%3Amemory%3A?initial_pool_size=0", adapter)
             in .my_sql?
               source = CQL::DatabaseSource.new(DB.open("sqlite3://%3Amemory%3A?initial_pool_size=0"))
               CQL::Schema.new(name, "mysql://localhost/cql_spec", adapter, source: source)
             in .postgres?, .cockroach_db?
               CQL::Schema.new(name, "postgres://localhost:1/none?initial_pool_size=0", adapter)
             end
    schema.table :dsl_owners do
      primary :id, Int64
    end
    schema.table :dsl_items do
      primary :id, Int64
      text :name
      integer :price, default: 1
      integer :legacy, null: true
      bigint :owner_id, null: true
      bigint :target_id, null: true
      varchar :target_type, null: true
      timestamps
      index :name, unique: true
      index [:target_type, :target_id]
    end
    schema
  end

  def self.alter(schema : CQL::Schema, reverting : Bool = false) : CQL::AlterTable
    CQL::AlterTable.new(schema.tables[:dsl_items], schema, reverting: reverting)
  end

  # The SQL, or the name of the unsupported-feature error the dialect answers with.
  def self.answer(&) : String
    sql = yield
    sql.empty? ? "" : "sql"
  rescue error : CQL::DialectError
    error.class.name
  end

  def self.node(call : Objects -> Nil) : Expression::DatabaseAction
    objects = Objects.new
    call.call(objects)
    objects.actions.first
  end

  def self.named_in?(text : String, verb : String) : Bool
    text.includes?("`#{verb}(") || text.includes?("`#{verb} ") || text.includes?("`#{verb}`")
  end
end

describe "the migration DSL, as a whole" do
  it "has a sample for every change of a change_table block, and none for a verb that is gone" do
    verbs = {{ CQL::AlterTable.methods.select(&.visibility.==(:public)).reject(&.annotation(Deprecated)).map(&.name.stringify).uniq }}
    (MigrationDslSpec::ALTER_PLUMBING - verbs).should be_empty
    (verbs - MigrationDslSpec::ALTER_PLUMBING).sort.should eq(MigrationDslSpec::ALTER.keys.sort!)
  end

  it "has a sample for every database-object verb" do
    verbs = {{ CQL::DatabaseObjects.methods.select(&.visibility.==(:public)).map(&.name.stringify).uniq }}
    verbs.sort.should eq(MigrationDslSpec::OBJECTS.keys.sort!)
  end

  it "accounts for every public verb of a migration" do
    verbs = {{ CQL::BaseMigration.methods.select(&.visibility.==(:public)).reject(&.annotation(Deprecated)).map(&.name.stringify).uniq }}
    (MigrationDslSpec::MIGRATION_PLUMBING - verbs).should be_empty
    known = MigrationDslSpec::ALTER.keys + MigrationDslSpec::CONTROL.keys + MigrationDslSpec::MIGRATION_PLUMBING
    (verbs - known).should be_empty
    # Every table change has its table-first form on the migration; the macros are not listed by the compiler.
    (MigrationDslSpec::ALTER.keys - verbs).should be_empty
    (MigrationDslSpec::CONTROL.keys - verbs - MigrationDslSpec::MIGRATION_MACROS).should be_empty
  end

  it "gets SQL or a named unsupported-feature error from every dialect, for every table change" do
    silent = [] of String
    MigrationDslSpec::ADAPTERS.each do |adapter|
      MigrationDslSpec::ALTER.each do |verb, sample|
        schema = MigrationDslSpec.schema(adapter)
        answer = MigrationDslSpec.answer do
          alter = MigrationDslSpec.alter(schema)
          sample.call.call(alter)
          alter.to_sql(schema.new_generator)
        end
        silent << "#{verb} on #{adapter}" if answer.empty?
      end
    end
    silent.sort.should eq(MigrationDslSpec::SILENT)
  end

  it "gets SQL or a named unsupported-feature error from every dialect, for every database object" do
    silent = [] of String
    MigrationDslSpec::ADAPTERS.each do |adapter|
      schema = MigrationDslSpec.schema(adapter)
      MigrationDslSpec::OBJECTS.each do |verb, sample|
        answer = MigrationDslSpec.answer { MigrationDslSpec.node(sample.call).accept(schema.new_generator) }
        silent << "#{verb} on #{adapter}" if answer.empty?
      end
    end
    silent.should be_empty
  end

  it "does every verb on PostgreSQL" do
    schema = MigrationDslSpec.schema(CQL::Adapter::Postgres)
    MigrationDslSpec::OBJECTS.each do |verb, sample|
      MigrationDslSpec.answer { MigrationDslSpec.node(sample.call).accept(schema.new_generator) }.should eq("sql"), verb
    end
    MigrationDslSpec::ALTER.each do |verb, sample|
      schema = MigrationDslSpec.schema(CQL::Adapter::Postgres)
      answer = MigrationDslSpec.answer do
        alter = MigrationDslSpec.alter(schema)
        sample.call.call(alter)
        alter.to_sql(schema.new_generator)
      end
      answer.should eq("sql"), verb
    end
  end

  it "knows for every table change whether a rollback undoes it" do
    MigrationDslSpec::ALTER.each do |verb, sample|
      schema = MigrationDslSpec.schema(CQL::Adapter::Postgres)
      alter = MigrationDslSpec.alter(schema, reverting: true)
      sample.call.call(alter)
      statements = alter.inverse_statements(schema.new_generator)
      case sample.undo
      in .reverses? then statements.should_not be_empty, "#{verb} has no inverse statement"
      in .nothing?  then statements.should be_empty, "#{verb} was expected to leave nothing to undo"
      in .refuses?  then fail "#{verb}: a refused sample belongs in IRREVERSIBLE_ALTER"
      end
    end
  end

  it "refuses to undo a table change that was not given what its inverse needs, naming the change" do
    MigrationDslSpec::IRREVERSIBLE_ALTER.each do |verb, call|
      schema = MigrationDslSpec.schema(CQL::Adapter::Postgres)
      alter = MigrationDslSpec.alter(schema, reverting: true)
      call.call(alter)
      error = expect_raises(CQL::IrreversibleMigration) { alter.inverse_statements(schema.new_generator) }
      error.message.to_s.should contain(verb)
      error.message.to_s.should contain("cannot be reversed: ")
    end
  end

  it "knows for every database object whether a rollback undoes it" do
    MigrationDslSpec::OBJECTS.each do |verb, sample|
      node = MigrationDslSpec.node(sample.call)
      case sample.undo
      in .reverses? then node.inverse.should_not be_nil, "#{verb} has no inverse"
      in .nothing?  then node.inverse.should be_nil, "#{verb} was expected to leave nothing to undo"
      in .refuses?  then expect_raises(CQL::IrreversibleMigration, verb) { node.inverse }
      end
    end
    MigrationDslSpec::IRREVERSIBLE_OBJECTS.each do |verb, call|
      error = expect_raises(CQL::IrreversibleMigration) { MigrationDslSpec.node(call).inverse }
      error.message.to_s.should contain("cannot be reversed: ")
      error.message.to_s.should contain(verb)
    end
  end

  it "names every verb in the migration DSL reference" do
    {
      MigrationDslSpec::ALTER_SECTION   => MigrationDslSpec::ALTER.keys,
      MigrationDslSpec::OBJECT_SECTION  => MigrationDslSpec::OBJECTS.keys,
      MigrationDslSpec::CONTROL_SECTION => MigrationDslSpec::CONTROL.keys,
    }.each do |text, verbs|
      verbs.reject { |verb| MigrationDslSpec.named_in?(text, verb) }.should be_empty
    end
  end

  it "points every control verb at a spec that exercises it" do
    MigrationDslSpec::CONTROL.each do |verb, name|
      path = File.join(__DIR__, "#{name}.cr")
      File.exists?(path).should be_true, name
      File.read(path).should match(/\b#{verb}\b/), "#{name} never calls #{verb}"
    end
  end
end
