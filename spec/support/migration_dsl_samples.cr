# The sample registry of the migration DSL: one call per verb, shared by
# spec/core/migration_dsl_completeness_spec.cr (generated SQL on every dialect) and
# validation/migration_dsl_live_spec.cr (the same calls against a live server).
module MigrationDslSpec
  # Whether a rollback can undo the sample: it does, it needs more than the sample gives, or there is
  # nothing to undo.
  enum Undo
    Reverses
    Refuses
    Nothing
  end

  record AlterSample, undo : Undo, call : CQL::AlterTable -> Nil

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
end
