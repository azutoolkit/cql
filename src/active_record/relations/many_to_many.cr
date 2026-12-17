require "./base_relation"
require "./many_collection"

module CQL::ActiveRecord::Relations
  # Enhanced many-to-many association module with improved type safety,
  # error handling, and performance optimizations.
  #
  # Provides methods to define and manage many-to-many relationships
  # through a join table with proper caching, lazy loading, and
  # comprehensive error handling.
  module ManyToMany
    include BaseRelation

    # Defines a many-to-many relationship between two models with enhanced features.
    # This method will define a getter method that returns a ManyCollection.
    # The collection can be used to add and remove records from the join table.
    #
    # - **param** : name (Symbol) - The name of the association
    # - **param** : klass (Class) - The target model class
    # - **param** : join_through (Symbol | Class) - The join table model or table name
    # - **param** : foreign_key (Symbol) - Foreign key for this model in join table (optional)
    # - **param** : association_foreign_key (Symbol) - Foreign key for target model in join table (optional)
    # - **param** : dependent (Symbol) - What happens to the targets when the owner is deleted or the association
    #   cleared (:destroy, :delete_all, :nullify); the join rows are always removed
    # - **param** : validate (Bool) - Whether to validate associated records
    # - **param** : autosave (Bool) - `build` and `<<` work on a new record and `<<` takes a new target; its `save`
    #   saves what they queued, writes the join rows and saves the loaded targets that changed, in one transaction
    #
    # **Example**
    # ```
    # class Movie
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :movies
    #
    #   property title : String = ""
    #   many_to_many :actors, Actor, join_through: MoviesActor,
    #     foreign_key: :movie_id, association_foreign_key: :actor_id,
    #     dependent: :destroy
    # end
    #
    # class Actor
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :actors
    #
    #   property name : String = ""
    #   many_to_many :movies, Movie, join_through: MoviesActor,
    #     foreign_key: :actor_id, association_foreign_key: :movie_id
    # end
    #
    # class MoviesActor
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :movies_actors
    #
    #   property movie_id : Int64?
    #   property actor_id : Int64?
    # end
    # ```
    macro many_to_many(name, klass, join_through, foreign_key = nil, association_foreign_key = nil, dependent = :nullify, validate = true, autosave = false)
      {% valid_dependents = %w[destroy delete_all nullify] %}
      {% unless dependent.is_a?(SymbolLiteral) && valid_dependents.includes?(dependent.id.stringify) %}
        {{ raise "CQL many_to_many error in #{@type}: unsupported dependent option `#{dependent}`. Supported options: #{valid_dependents.join(", ")}." }}
      {% end %}

      {% unless autosave == true || autosave == false %}
        {{ raise "CQL many_to_many error in #{@type}: `autosave:` for `#{name.id}` is true or false, got #{autosave}." }}
      {% end %}
      {% for side in [@type, klass.resolve?] %}
        {% if side && side.constant(:CQL_PRIMARY_KEY_TYPE) && side.constant(:CQL_PRIMARY_KEY_TYPE).resolve < Tuple %}
          {{ raise "CQL many_to_many error in #{@type}: #{side} has a composite primary key, and associations do not support composite keys yet: read the related records with a query (`where(...)`) instead." }}
        {% end %}
      {% end %}

      apply_on_delete {{name}}

      # Determine foreign key names if not provided
      {% if foreign_key %}
        {% fk = foreign_key.id %}
      {% else %}
        {% fk = "#{@type.name.split("::").last.underscore.id}_id".id %}
      {% end %}
      {% if association_foreign_key %}
        {% target_fk = association_foreign_key.id %}
      {% else %}
        {% target_fk = "#{klass.stringify.split("::").last.underscore.id}_id".id %}
      {% end %}

      # Determine join table class
      {% join_class = join_through.is_a?(Path) ? join_through : join_through.camelcase.id %}

      # Instance variable for memoizing the collection
      @[DB::Field(ignore: true)]
      @_{{name.id}} : CQL::ActiveRecord::Relations::ManyCollection({{klass.id}}, {{join_class}}, Pk)?

      # Enhanced getter with caching and proper error handling
      @[DB::Field(ignore: true)]
      def {{name.id}} : CQL::ActiveRecord::Relations::ManyCollection({{klass.id}}, {{join_class}}, Pk)
        collection = _cql_{{name.id}}_collection
        collection._strict_reads = strict_loading? ? {self.class.name, {{name.id.stringify}}} : nil
        collection
      end

      private def _cql_{{name.id}}_collection : CQL::ActiveRecord::Relations::ManyCollection({{klass.id}}, {{join_class}}, Pk)
        {% if autosave %}
          if collection = @_{{name.id}}
            return collection._adopt(id)
          end
        {% else %}
          return @_{{name.id}}.not_nil! if @_{{name.id}}
        {% end %}

        # With autosave a new owner gets a collection too, which only queues records until the owner is saved
        parent_id = {% if autosave %}id{% else %}safe_id(self, Pk){% end %}

        # Build base query; the collection scopes it through the join table
        base_query = safe_db_operation do
          build_query({{klass.id}})
        end

        @_{{name.id}} = CQL::ActiveRecord::Relations::ManyCollection({{klass.id}}, {{join_class}}, Pk).new(
          key: :{{fk}},
          id: parent_id,
          target_key: :{{target_fk}},
          query: base_query,
          dependent: {{dependent}},
          validate: {{validate}},
          autosave: {{autosave}},
          binding: binding
        )
      end

      {% if autosave %}
        cql_autosave_many_to_many {{name}}
      {% end %}

      # :nodoc:
      # A many-to-many association: `accepts_nested_attributes_for` refuses it.
      def self._cql_many_to_many_{{name.id}} : Nil
      end

      # :nodoc:
      # Preloads `{{name.id}}`, then *rest* on the records it read (see `Preloading`).
      def self._preload_tree_{{name.id}}(records : Array(self), rest : Array(Array(Symbol))) : Nil
        _preload_{{name.id}}(records)
        CQL::ActiveRecord::Preloading.nested(rest.empty? ? [] of {{klass.id}} : records.flat_map(&.{{name.id}}.to_a), rest)
      end

      # :nodoc:
      def self._preload_path_{{name.id}}(rest : Array(Symbol)) : Array(Symbol)
        CQL::ActiveRecord::Preloading.nested_path(self, :{{name.id}}, {{klass.id}}, rest)
      end

      # Batch the join rows and targets on the same binding, replacing struct
      # parents after injecting their collections.
      def self._preload_{{name.id}}(records : Array(self), chunk_size : Int32 = {{klass.id}}.adapter.dialect.max_bind_params - 1) : Nil
        binding = preload_binding(records)
        strict = records.any?(&.strict_loading?) || nil
        links = [] of Tuple(String, String)
        CQL::ActiveRecord::IdChunks.each(records.compact_map(&.id), chunk_size) do |ids|
          joins = CQL::Query.new({{join_class}}.on(binding).schema).from({{join_class}}.table)
            .select(:{{fk}}, :{{target_fk}}).where({ :{{fk}} => ids })
          joins.all(as: {DB::Any | UUID, DB::Any | UUID}).each do |owner_id, target_id|
            links << {owner_id.to_s, target_id.to_s} unless owner_id.nil? || target_id.nil?
          end
        end
        targets = {} of String => {{klass.id}}
        CQL::ActiveRecord::IdChunks.each(links.map(&.[1]).uniq!, chunk_size) do |ids|
          {{klass.id}}.on(binding).strict_loading(strict).query.where_primary_key(ids).all.each do |target|
            targets[target.id!.to_s] = target
          end
        end
        grouped = {} of String => Array({{klass.id}})
        links.uniq.each do |owner_id, target_id|
          if target = targets[target_id]?
            (grouped[owner_id] ||= [] of {{klass.id}}) << target
          end
        end
        records.map! do |record|
          if id = record.id
            record.{{name.id}}._inject_preloaded(grouped[id.to_s]? || [] of {{klass.id}})
          end
          record
        end
      end

      # Reload the association and clear the memoized value
      def reload_{{name.id}} : CQL::ActiveRecord::Relations::ManyCollection({{klass.id}}, {{join_class}}, Pk)
        @_{{name.id}} = nil
        {{name.id}}.reload
        {{name.id}}
      end

      # Check if the association is loaded
      def {{name.id}}_loaded? : Bool
        !@_{{name.id}}.nil? && @_{{name.id}}.not_nil!.loaded?
      end

      # :nodoc:
      # What `clear_association_caches` calls; the name cannot collide with a `clear_<association>`.
      def _forget_{{name.id}}_association : Nil
        clear_{{name.id}}_cache
      end

      # Clear the memoized association (useful for testing)
      def clear_{{name.id}}_cache
        @_{{name.id}} = nil
      end

      # Removes the owner's join rows and applies the `dependent:` strategy to the targets in the
      # database, loaded or not; `delete!` calls it
      def handle_{{name.id}}_dependency : Nil
        clear_{{name.id}}_cache
        collection = {{name.id}}

        {% if dependent == :destroy %}
          collection.clear_with_destroy
        {% elsif dependent == :delete_all %}
          collection.clear_with_delete
        {% else %}
          collection.clear_join_records
        {% end %}
      end

      # Count associated records without loading them
      def {{name.id}}_count : Int64
        {% if autosave %}return 0_i64 if id.nil?{% end %}
        return @_{{name.id}}.not_nil!.size.to_i64 if @_{{name.id}} && @_{{name.id}}.not_nil!.loaded?

        parent_id = safe_id(self, Pk)

        safe_db_operation do
           CQL::Query
             .new({{join_class}}.on(binding).schema)
             .from({{join_class}}.table)
             .where({ :{{fk}} => CQL::ActiveRecord::IdChunks.bound(parent_id) })
             .count
             .get(Int64?) || 0_i64
         end
      end

      # Check if any associated records exist without loading them
      def {{name.id}}_any? : Bool
        {% if autosave %}return false if id.nil?{% end %}
        return !@_{{name.id}}.not_nil!.empty? if @_{{name.id}} && @_{{name.id}}.not_nil!.loaded?

        parent_id = safe_id(self, Pk)

        safe_db_operation do
          begin
            result = CQL::Query
              .new({{join_class}}.on(binding).schema)
              .from({{join_class}}.table)
              .where({ :{{fk}} => CQL::ActiveRecord::IdChunks.bound(parent_id) })
              .limit(1)
              .first({{join_class}})
            !result.nil?
          rescue DB::NoResultsError
            false
          end
        end
      end

      # Check if a specific record is associated
      def {{name.id}}_include?(record : {{klass.id}}) : Bool
        {% if autosave %}return false if id.nil?{% end %}
        return {{name.id}}.includes?(record) if @_{{name.id}} && @_{{name.id}}.not_nil!.loaded?

        parent_id = safe_id(self, Pk)
        target_id = target_record_id(record)

        safe_db_operation do
          begin
            result = CQL::Query
              .new({{join_class}}.on(binding).schema)
              .from({{join_class}}.table)
              .where({ :{{fk}} => CQL::ActiveRecord::IdChunks.bound(parent_id), :{{target_fk}} => CQL::ActiveRecord::IdChunks.bound(target_id) })
              .limit(1)
              .first({{join_class}})
            !result.nil?
          rescue DB::NoResultsError
            false
          end
        end
      end

      # Get IDs of associated records without loading full records
      def {{name.id}}_ids
        {% if autosave %}return {{name.id}}.ids if id.nil?{% end %}
        return {{name.id}}.ids if @_{{name.id}} && @_{{name.id}}.not_nil!.loaded?

        parent_id = safe_id(self, Pk)

                 safe_db_operation do
           records = CQL::Query
             .new({{join_class}}.on(binding).schema)
             .from({{join_class}}.table)
             .where({ :{{fk}} => CQL::ActiveRecord::IdChunks.bound(parent_id) })
             .all({{join_class}})

           records.compact_map { |record| {{klass.id}}.id_from(record.attributes[:{{target_fk}}]?) }
         end
      end

      # Set associated record IDs (replaces current associations)
      def {{name.id}}_ids=(ids : Array)
        {{name.id}}.ids = ids
      end

      # Add a single record to the association
      {%
        name_str = name.id.stringify
        singular_name = name_str.ends_with?("s") ? name_str[0..-2] : name_str
      %}
      def add_{{singular_name.id}}(record : {{klass.id}}) : Bool
        {{name.id}} << record
        true
      rescue ex : RelationError
        false
      end

      # Remove a single record from the association
      def remove_{{singular_name.id}}(record : {{klass.id}}) : Bool
        result = {{name.id}}.delete(record)
        !result.nil?
      end

      # Find associated records with given attributes
      def find_{{name.id}}(**attributes) : Array({{klass.id}})
        {{name.id}}.find(**attributes)
      end

      # Find first associated record with given attributes
      def find_{{name.id}}_by(**attributes) : {{klass.id}}?
        {{name.id}}.find_by(**attributes)
      end
    end
  end
end
