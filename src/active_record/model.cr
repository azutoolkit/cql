require "./definition"
require "./bound_model"
require "./association_registry"
require "./dsl/column"
require "./typed_columns"
require "./schema_validator"
require "./queryable"
require "./bulk_insert"
require "./id_chunks"
require "./column_check"
require "./block_record"
require "./insertable"
require "./updateable"
require "./deleteable"
require "./validations"
require "./attributes"
require "./callbacks"
require "./dependents"
require "./persistence"
require "./identifyable"
require "./relations"
require "./scopes"
require "./transactional"
require "./optimistic_locking"
require "./pagination"
require "./in_place_updates"
require "./secure_token"
require "./secure_password"
require "./preloading"
require "./eager_loading"
require "./strict_loading"
require "./single_table_inheritance"
require "./normalization"
require "./store"
require "./signed_id"
require "./sharding"

module CQL
  alias Model = CQL::ActiveRecord::Model

  module ActiveRecord
    # The Model module provides Active Record functionality for your models.
    # It combines validations, callbacks, persistence, and relationship handling
    # following SOLID principles.
    #
    # **Example** Using the Model module
    #
    # ```
    # class Article
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :posts
    #
    #   property title : String = ""
    #   property body : String?
    #   property user_id : Int64 = 0_i64
    #   property published : Bool = false
    #
    #   validate :title, presence: true, size: 3..100
    #
    #   before_validation :strip_title
    #
    #   belongs_to :user, User, :user_id
    #
    #   def initialize(@title : String = "", @user_id : Int64 = 0_i64)
    #   end
    #
    #   private def strip_title
    #     @title = @title.strip
    #   end
    # end
    # ```
    module Model(Pk)
      macro included
        CQL_PRIMARY_KEY_TYPE = {{Pk}}

        include DB::Serializable
        include DB::Serializable::NonStrict
        include CQL::ActiveRecord::Bindable
        include CQL::ActiveRecord::Definition
        include CQL::ActiveRecord::TypedColumns
        include CQL::ActiveRecord::Identifyable
        include CQL::ActiveRecord::Attributes
        include CQL::ActiveRecord::Callbacks
        include CQL::ActiveRecord::Validations
        include CQL::ActiveRecord::Queryable
        include CQL::ActiveRecord::Preloading
        include CQL::ActiveRecord::EagerLoading
        include CQL::ActiveRecord::StrictLoading
        include CQL::ActiveRecord::Insertable
        include CQL::ActiveRecord::Updateable
        include CQL::ActiveRecord::Deleteable
        include CQL::ActiveRecord::Persistence
        include CQL::ActiveRecord::InPlaceUpdates
        include CQL::ActiveRecord::Dependents
        include CQL::ActiveRecord::Relations
        include CQL::ActiveRecord::Scopes
        include CQL::ActiveRecord::Transactional
        include CQL::ActiveRecord::Pagination
        include CQL::ActiveRecord::SecureToken
        include CQL::ActiveRecord::SecurePassword
        include CQL::ActiveRecord::SingleTableInheritance
        include CQL::ActiveRecord::Normalization
        include CQL::ActiveRecord::Store
        include CQL::ActiveRecord::SignedId
        include CQL::ActiveRecord::Sharding
      end

      macro finished
        {% for registry_constant in CQL::ActiveRecord::AssociationRegistry.constants %}
          {% metadata = CQL::ActiveRecord::AssociationRegistry.constant(registry_constant).resolve %}
          {% kind = metadata.constant(:KIND) %}
          {% owner = metadata.constant(:OWNER).resolve %}
          {% if owner.constant(:CQL_PRIMARY_KEY_TYPE) && owner.constant(:CQL_PRIMARY_KEY_TYPE).resolve < Tuple %}
            {{ raise "CQL #{kind == :polymorphic ? "belongs_to".id : kind.id} error in #{owner}: #{owner} has a composite primary key, and associations do not support composite keys yet: read the related records with a query (`where(...)`) instead." }}
          {% end %}
          {% if kind == :polymorphic %}
            {% association = metadata.constant(:ASSOCIATION) %}
            {% foreign_key = metadata.constant(:FOREIGN_KEY) %}
            {% foreign_type = metadata.constant(:FOREIGN_TYPE) %}
            {% fk_getter = ([owner] + owner.ancestors.reject { |ancestor| ancestor.module? || %w[Reference Object Struct Value].includes?(ancestor.name.stringify) }).map(&.methods).reduce { |all, defs| all + defs }.find { |method| method.name == foreign_key.id.stringify && method.args.empty? } %}
            {% type_getter = ([owner] + owner.ancestors.reject { |ancestor| ancestor.module? || %w[Reference Object Struct Value].includes?(ancestor.name.stringify) }).map(&.methods).reduce { |all, defs| all + defs }.find { |method| method.name == foreign_type.id.stringify && method.args.empty? } %}
            {% unless fk_getter && type_getter %}
              {{ raise "CQL belongs_to error in #{owner}: polymorphic `#{association.id}` needs `#{foreign_key.id}` and `#{foreign_type.id}`. Add them before the association, for example `property #{foreign_key.id} : Int64?` and `property #{foreign_type.id} : String?`." }}
            {% end %}
            {% unless type_getter.return_type.stringify.split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" }.join("|") == "String" %}
              {{ raise "CQL belongs_to error in #{owner}: `#{foreign_type.id}`, the type column of polymorphic `#{association.id}`, must be a String (nilable), not #{type_getter.return_type}." }}
            {% end %}
            {% fk_type = fk_getter.return_type.stringify.split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" }.join(" | ") %}
            {% for target_path in metadata.constant(:TARGETS) %}
              {% written = target_path.stringify %}
              {% scopes = written.starts_with?("::") ? [] of Nil : owner.name(generic_args: false).split("::") %}
              {% target = nil %}
              {% for depth in (0..scopes.size) %}
                {% prefix = scopes[0...(scopes.size - depth)].map { |scope| "::" + scope }.join("") %}
                {% target = target || parse_type(prefix + (written.starts_with?("::") ? written : "::" + written)).resolve? %}
              {% end %}
              {% unless target %}
                {{ raise "CQL belongs_to error in #{owner}: polymorphic `#{association.id}` lists #{target_path}, but that model type was not found." }}
              {% end %}
              {% target_id_getter = ([target] + target.ancestors.reject { |ancestor| ancestor.module? || %w[Reference Object Struct Value].includes?(ancestor.name.stringify) }).map(&.methods).reduce { |all, defs| all + defs }.find { |method| method.name == "id!" && method.args.empty? } %}
              {% if target_id_getter %}
                {% pk_type = (([target] + target.ancestors.reject(&.module?)).map(&.constant(:CQL_PRIMARY_KEY_TYPE)).find { |key_type| key_type } || target_id_getter.return_type).stringify.split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" }.join(" | ") %}
                {% unless fk_type == pk_type %}
                  {{ raise "CQL belongs_to error in #{owner}: `#{foreign_key.id}` of polymorphic `#{association.id}` is " + fk_type + ", but #{target}'s primary key is " + pk_type + ". Every model it lists needs the key type of `#{foreign_key.id}`." }}
                {% end %}
              {% end %}
            {% end %}
          {% else %}
          {% target_path = metadata.constant(:TARGET) %}
          {% global = target_path.stringify.starts_with?("::") %}
          {% target_name = global ? target_path.stringify : "::" + target_path.stringify %}
          {% scopes = global ? [] of Nil : owner.name(generic_args: false).split("::") %}
          {% target = nil %}
          {% for depth in (0..scopes.size) %}
            {% prefix = scopes[0...(scopes.size - depth)].map { |scope| "::" + scope }.join("") %}
            {% target = target || parse_type(prefix + target_name).resolve? %}
          {% end %}
          {% association = metadata.constant(:ASSOCIATION) %}
          {% foreign_key = metadata.constant(:FOREIGN_KEY) %}

          {% unless target %}
            {{ raise "CQL association error in #{owner}: association `#{association}` references #{target_path}, but that model type was not found. Define the target model or require the file that defines it before compiling." }}
          {% end %}

          {% if kind == :through %}
            # Expanded only to check the through and source associations when the program compiles
            if false
              ::CQL::ActiveRecord::Relations::Through.plan({{ owner }}, {{ association }}, {{ metadata.constant(:THROUGH) }}, {{ metadata.constant(:SOURCE) }}, {{ target }})
            end
          {% end %}

          {% if (kind == :has_many || kind == :has_one) && metadata.constant(:AS) %}
            {% side = nil %}
            {% for candidate_constant in CQL::ActiveRecord::AssociationRegistry.constants %}
              {% candidate = CQL::ActiveRecord::AssociationRegistry.constant(candidate_constant).resolve %}
              {% if candidate.constant(:KIND) == :polymorphic && candidate.constant(:OWNER).resolve == target && candidate.constant(:ASSOCIATION) == metadata.constant(:AS) %}
                {% side = candidate %}
              {% end %}
            {% end %}
            {% unless side %}
              {{ raise "CQL #{kind.id} error in #{owner}: `#{association.id}` is the other side of `#{metadata.constant(:AS).id}`, but #{target} declares no polymorphic belongs_to of that name. Add `belongs_to #{metadata.constant(:AS)}, polymorphic: [#{owner}]` to #{target}." }}
            {% end %}
            {% listed_owner = false %}
            {% for listed in side.constant(:TARGETS) %}
              {% written = listed.stringify %}
              {% scopes = written.starts_with?("::") ? [] of Nil : target.name(generic_args: false).split("::") %}
              {% for depth in (0..scopes.size) %}
                {% prefix = scopes[0...(scopes.size - depth)].map { |scope| "::" + scope }.join("") %}
                {% if parse_type(prefix + (written.starts_with?("::") ? written : "::" + written)).resolve? == owner %}
                  {% listed_owner = true %}
                {% end %}
              {% end %}
            {% end %}
            {% unless listed_owner %}
              {{ raise "CQL #{kind.id} error in #{owner}: `#{association.id}` reads #{target}'s polymorphic `#{metadata.constant(:AS).id}`, which does not list #{owner}: add it to `polymorphic: [...]` there." }}
            {% end %}
            {% unless side.constant(:FOREIGN_KEY) == foreign_key && side.constant(:FOREIGN_TYPE) == metadata.constant(:FOREIGN_TYPE) %}
              {{ raise "CQL #{kind.id} error in #{owner}: `#{association.id}` uses #{target}'s columns `#{foreign_key.id}` and `#{metadata.constant(:FOREIGN_TYPE).id}`, but polymorphic `#{metadata.constant(:AS).id}` is stored in `#{side.constant(:FOREIGN_KEY).id}` and `#{side.constant(:FOREIGN_TYPE).id}`: pass those as `foreign_key:` and `foreign_type:`." }}
            {% end %}
          {% end %}

          {% if target.constant(:CQL_PRIMARY_KEY_TYPE) && target.constant(:CQL_PRIMARY_KEY_TYPE).resolve < Tuple %}
            {{ raise "CQL #{kind.id} error in #{owner}: `#{association.id}` reads #{target}, which has a composite primary key, and associations do not support composite keys yet: read the related records with a query (`where(...)`) instead." }}
          {% end %}

          {% if (kind == :has_many || kind == :has_one) && metadata.has_constant?(:INVERSE_OF) && metadata.constant(:INVERSE_OF).is_a?(SymbolLiteral) %}
            # Typed (never called) so that a wrong `inverse_of:` is a compile error even when nothing reads the association
            ->(owner : {{ owner }}, record : {{ target }}) { owner._inverse_{{ association.id }}(record) }
          {% end %}

          {% if kind == :has_many || kind == :has_one %}
            {% target_key = target.constant(:CQL_PRIMARY_KEY_COLUMN) || :id %}
            {% if foreign_key.id == target_key.id %}
              {{ raise "CQL #{kind.id} error in #{owner}: foreign key `#{foreign_key.id}` is the primary key of #{target}. Associations whose foreign key is the target's primary key (shared primary keys) are not supported: give #{target} its own key column and a separate `#{foreign_key.id}` column, or declare the association from #{target} with belongs_to." }}
            {% end %}
          {% end %}

          {% if kind == :belongs_to && metadata.constant(:COUNTER_CACHE) %}
            {% counter = metadata.constant(:COUNTER_CACHE) %}
            {% counter_getter = ([target] + target.ancestors.reject { |ancestor| ancestor.module? || %w[Reference Object Struct Value].includes?(ancestor.name.stringify) }).map(&.methods).reduce { |all, defs| all + defs }.find { |method| method.name == counter.id.stringify && method.args.empty? } %}
            {% unless counter_getter && ["Int32", "Int64", "::Int32", "::Int64"].includes?(counter_getter.return_type.stringify) %}
              {{ raise "CQL belongs_to error in #{owner}: `#{association.id}` keeps its count in #{target}'s `#{counter.id}`, which #{target} must declare as a non-nil integer with a default, for example `property #{counter.id} : Int32 = 0`#{counter_getter ? ", not #{counter_getter.return_type}".id : "".id}." }}
            {% end %}
          {% end %}

          {% if kind == :belongs_to && metadata.constant(:TOUCH) %}
            {% touched = metadata.constant(:TOUCH) %}
            {% time_getter = ([target] + target.ancestors.reject { |ancestor| ancestor.module? || %w[Reference Object Struct Value].includes?(ancestor.name.stringify) }).map(&.methods).reduce { |all, defs| all + defs }.find { |method| method.name == touched.id.stringify && method.args.empty? } %}
            {% time_type = time_getter && time_getter.return_type.stringify.gsub(/\?$/, "").split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" } %}
            {% unless time_type && time_type.size == 1 && ["Time", "::Time"].includes?(time_type.first) %}
              {{ raise "CQL belongs_to error in #{owner}: `#{association.id}` touches #{target}'s `#{touched.id}`, which #{target} must declare as a time, for example `property #{touched.id} : Time?`#{time_getter ? ", not #{time_getter.return_type}".id : "".id}." }}
            {% end %}
          {% end %}

          {% if kind == :belongs_to %}
            {% fk_getter = ([owner] + owner.ancestors.reject { |ancestor| ancestor.module? || %w[Reference Object Struct Value].includes?(ancestor.name.stringify) }).map(&.methods).reduce { |all, defs| all + defs }.find { |method| method.name == foreign_key.id.stringify && method.args.empty? } %}
            {% unless fk_getter %}
              {% if metadata.constant(:DERIVED_KEY) %}
                {{ raise "CQL belongs_to error in #{owner}: foreign key `#{foreign_key}`, derived from the association name, is not defined. Add a typed getter/property before the association, for example `property #{foreign_key.id} : #{target}.id_type?`, or name the key the model has: `belongs_to #{metadata.constant(:ASSOCIATION)}, #{target}, :your_key`." }}
              {% else %}
                {{ raise "CQL belongs_to error in #{owner}: foreign key `#{foreign_key}` is not defined. Add a typed getter/property before the association, for example `property #{foreign_key.id} : #{target}.id_type?`." }}
              {% end %}
            {% end %}

            {% target_id_getter = ([target] + target.ancestors.reject { |ancestor| ancestor.module? || %w[Reference Object Struct Value].includes?(ancestor.name.stringify) }).map(&.methods).reduce { |all, defs| all + defs }.find { |method| method.name == "id!" && method.args.empty? } %}
            {% if target_id_getter %}
              {% fk_type = fk_getter.return_type.stringify.split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" }.join(" | ") %}
              {% pk_type = (([target] + target.ancestors.reject(&.module?)).map(&.constant(:CQL_PRIMARY_KEY_TYPE)).find { |key_type| key_type } || target_id_getter.return_type).stringify.split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" }.join(" | ") %}
              {% unless fk_type == pk_type %}
                {{ raise "CQL belongs_to error in #{owner}: foreign key `#{foreign_key}` type " + fk_type + " does not match #{target}.id! primary key type " + pk_type + ". Change `#{foreign_key}` to " + pk_type + " or update the target model primary key type." }}
              {% end %}
            {% end %}
          {% elsif kind == :has_many %}
            {% parent_id_getter = ([owner] + owner.ancestors.reject { |ancestor| ancestor.module? || %w[Reference Object Struct Value].includes?(ancestor.name.stringify) }).map(&.methods).reduce { |all, defs| all + defs }.find { |method| method.name == "id!" && method.args.empty? } %}
            {% target_fk_getter = ([target] + target.ancestors.reject { |ancestor| ancestor.module? || %w[Reference Object Struct Value].includes?(ancestor.name.stringify) }).map(&.methods).reduce { |all, defs| all + defs }.find { |method| method.name == foreign_key.id.stringify && method.args.empty? } %}
            {% unless target_fk_getter %}
              {{ raise "CQL has_many error in #{owner}: target model #{target} does not define foreign key `#{foreign_key}`. Add a typed getter/property to #{target}, for example `property #{foreign_key.id} : #{parent_id_getter ? parent_id_getter.return_type : "ParentPk"}?`." }}
            {% end %}
            {% if parent_id_getter %}
              {% fk_type = target_fk_getter.return_type.stringify.split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" }.join(" | ") %}
              {% pk_type = (([owner] + owner.ancestors.reject(&.module?)).map(&.constant(:CQL_PRIMARY_KEY_TYPE)).find { |key_type| key_type } || parent_id_getter.return_type).stringify.split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" }.join(" | ") %}
              {% unless fk_type == pk_type %}
                {{ raise "CQL has_many error in #{owner}: target foreign key #{target}##{foreign_key.id} type " + fk_type + " does not match #{owner}.id! primary key type " + pk_type + ". Change `#{foreign_key}` to " + pk_type + " or update the parent model primary key type." }}
              {% end %}
            {% end %}
          {% end %}
          {% end %}
        {% end %}
      end
    end
  end
end
