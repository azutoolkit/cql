require "./base_relation"

module CQL::ActiveRecord::Relations
  # Enhanced belongs_to association module with improved type safety,
  # error handling, and performance optimizations.
  #
  # Provides methods to define and manage many-to-one relationships
  # with proper caching, lazy loading, and comprehensive error handling.
  module BelongsTo
    include BaseRelation

    # Define the belongs_to association with enhanced features
    # - **param** : assoc (Symbol) - Association name
    # - **param** : klass (Class) - Associated model class
    # - **param** : foreign_key (Symbol) - Foreign key column name; `:<assoc>_id` when left out
    # - **param** : optional (Bool) - Whether association can be nil
    # - **param** : cache (Bool) - Whether to cache the associated record
    # - **param** : counter_cache (Bool | Symbol) - Keep a count of these records in a column of the parent:
    #   `true` names it after this model (`Comment` counts in `comments_count`), a Symbol names it. Creating,
    #   destroying or moving a record adds or subtracts one there, in the same transaction; see
    #   `Relations::ParentWrites`.
    # - **param** : touch (Bool | Symbol) - Set a time column of the parent to now whenever one of these records is
    #   created, updated or destroyed: `true` sets `updated_at`, a Symbol names the column. An update that changes the
    #   key touches the old parent and the new one; see `Relations::ParentWrites`.
    # - **param** : autosave (Bool) - Accept an unsaved parent in the writer and save the parent this record holds
    #   (new, or with unsaved changes) before the record, in its transaction; see `Relations::Autosave`.
    #
    # **Example**
    # ```
    # class Comment
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :comments
    #
    #   property user_id : Int64?
    #   belongs_to :user, User # the key is :user_id
    #
    #   property author_id : Int64?
    #   belongs_to :writer, User, :author_id
    # end
    # ```
    #
    # A record that belongs to one of several models lists them with `polymorphic:`; see
    # `Relations::Polymorphic`:
    #
    # ```
    # property commentable_id : Int64?
    # property commentable_type : String?
    # belongs_to :commentable, polymorphic: [Post, Photo]
    # ```
    macro belongs_to(assoc, klass = nil, foreign_key = nil, optional = true, cache = true, polymorphic = nil, foreign_type = nil, counter_cache = nil, touch = nil, autosave = false)
      {% if polymorphic %}
        {% unless klass == nil && optional == true && cache == true && counter_cache == nil && touch == nil && autosave == false %}
          {{ raise "CQL belongs_to error in #{@type}: `#{assoc.id}` is polymorphic, so it takes the models in `polymorphic:` and only `foreign_key:` and `foreign_type:` besides; it is always optional and cached, and keeps no counter cache, touches no parent and does not autosave." }}
        {% end %}
        cql_belongs_to_polymorphic {{assoc}}, {{polymorphic}}, {{foreign_key}}, {{foreign_type}}
      {% elsif foreign_type %}
        {{ raise "CQL belongs_to error in #{@type}: `foreign_type:` for `#{assoc.id}` names the type column of a polymorphic association; add `polymorphic: [...]` or remove it." }}
      {% elsif klass == nil %}
        {{ raise "CQL belongs_to error in #{@type}: `#{assoc.id}` needs the model it belongs to, for example `belongs_to :user, User`, or `polymorphic: [Post, Photo]`." }}
      {% else %}
      {% unless assoc.is_a?(SymbolLiteral) %}
        {{ raise "CQL belongs_to error in #{@type}: association name must be a symbol literal, for example `belongs_to :user, User, :user_id`." }}
      {% end %}
      {% derived_key = foreign_key.is_a?(NilLiteral) %}
      {% foreign_key = "#{assoc.id}_id".id.symbolize if derived_key %}
      {% unless foreign_key.is_a?(SymbolLiteral) %}
        {{ raise "CQL belongs_to error in #{@type}: foreign_key must be a symbol literal, for example `belongs_to :user, User, :user_id`." }}
      {% end %}

      {% unless counter_cache == nil || counter_cache == false || counter_cache == true || counter_cache.is_a?(SymbolLiteral) %}
        {{ raise "CQL belongs_to error in #{@type}: `counter_cache:` for `#{assoc.id}` is true or the parent's column, such as :comments_count, got #{counter_cache}." }}
      {% end %}
      {% unless touch == nil || touch == false || touch == true || touch.is_a?(SymbolLiteral) %}
        {{ raise "CQL belongs_to error in #{@type}: `touch:` for `#{assoc.id}` is true or the parent's time column, such as :edited_at, got #{touch}." }}
      {% end %}
      {% unless autosave == true || autosave == false %}
        {{ raise "CQL belongs_to error in #{@type}: `autosave:` for `#{assoc.id}` is true or false, got #{autosave}." }}
      {% end %}
      {% if autosave && !cache %}
        {{ raise "CQL belongs_to error in #{@type}: `#{assoc.id}` autosaves the parent it holds, so it needs `cache: true`." }}
      {% end %}
      {% if touch == true %}
        {% touch = :updated_at %}
      {% elsif touch == false %}
        {% touch = nil %}
      {% end %}
      {% if counter_cache == true %}
        {% singular = @type.name(generic_args: false).split("::").last.underscore %}
        {% if singular =~ ::CQL::Inflector::IRREGULAR || singular =~ /(us|is|fe|[^aeiou]o)$/ || singular =~ /[^s]s$/ %}
          {{ raise "CQL belongs_to error in #{@type}: the counter column of `#{assoc.id}` is named after #{@type}, whose plural is not regular: name it, for example `counter_cache: :#{singular.id}_count`." }}
        {% elsif singular =~ /[^aeiou]y$/ %}
          {% counter_cache = (singular[0...-1] + "ies_count").id.symbolize %}
        {% elsif singular =~ /(s|x|z|ch|sh)$/ %}
          {% counter_cache = (singular + "es_count").id.symbolize %}
        {% else %}
          {% counter_cache = (singular + "s_count").id.symbolize %}
        {% end %}
      {% end %}

      module ::CQL::ActiveRecord::AssociationRegistry::{{@type.name.gsub(/::/, "__").id}}__belongs_to__{{assoc.id}}
        KIND = :belongs_to
        OWNER = {{@type}}
        TARGET = {{klass}}
        ASSOCIATION = {{assoc}}
        FOREIGN_KEY = {{foreign_key}}
        DERIVED_KEY = {{derived_key}}
        COUNTER_CACHE = {{counter_cache == false ? nil : counter_cache}}
        TOUCH = {{touch}}
      end

      {% if target_model = klass.resolve? %}
        {% fk_getter = @type.methods.find { |method| method.name == foreign_key.id.stringify && method.args.empty? } %}
        {% unless fk_getter %}
          {% if derived_key %}
            {{ raise "CQL belongs_to error in #{@type}: foreign key `#{foreign_key}`, derived from the association name, is not defined. Add a typed getter/property before the association, for example `property #{foreign_key.id} : #{klass}.id_type?`, or name the key the model has: `belongs_to #{assoc}, #{klass}, :your_key`." }}
          {% else %}
            {{ raise "CQL belongs_to error in #{@type}: foreign key `#{foreign_key}` is not defined. Add a typed getter/property before the association, for example `property #{foreign_key.id} : #{klass}.id_type?`." }}
          {% end %}
        {% end %}
        {% for side in [@type, target_model] %}
          {% if side.constant(:CQL_PRIMARY_KEY_TYPE) && side.constant(:CQL_PRIMARY_KEY_TYPE).resolve < Tuple %}
            {{ raise "CQL belongs_to error in #{@type}: #{side} has a composite primary key, and associations do not support composite keys yet: read the related records with a query (`where(...)`) instead." }}
          {% end %}
        {% end %}
        {% target_id_getter = target_model.methods.find { |method| method.name == "id!" && method.args.empty? } %}
        {% if target_id_getter %}
          {% fk_type = fk_getter.return_type.stringify.split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" }.join(" | ") %}
          {% pk_type = (target_model.constant(:CQL_PRIMARY_KEY_TYPE) || target_id_getter.return_type).stringify.split("|").map(&.strip).reject { |part| part == "Nil" || part == "::Nil" }.join(" | ") %}
          {% unless fk_type == pk_type %}
            {{ raise "CQL belongs_to error in #{@type}: foreign key `#{foreign_key}` type " + fk_type + " does not match #{klass}.id! primary key type " + pk_type + ". Change `#{foreign_key}` to " + pk_type + " or update the target model primary key type." }}
          {% end %}
        {% end %}
      {% end %}

      # The declared type of the foreign key, when its getter states one: the cache remembers the key it was loaded for.
      {% key_method = @type.methods.find { |method| method.name == foreign_key.id.stringify && method.args.empty? } %}
      {% key_type = key_method && key_method.return_type %}

      {% if counter_cache.is_a?(SymbolLiteral) %}
        cql_counter_cache {{assoc}}, {{klass}}, {{foreign_key}}, {{counter_cache}}
      {% end %}
      {% if touch %}
        cql_touch {{assoc}}, {{klass}}, {{foreign_key}}, {{touch}}
      {% end %}
      {% if autosave %}
        cql_autosave_belongs_to {{assoc}}, {{foreign_key}}, {{!!key_type}}
      {% end %}

      # Cache variable for the associated record (if caching enabled)
      {% if cache %}
        {% if key_type %}
          @[DB::Field(ignore: true)]
          @_{{assoc.id}}_key : {{key_type}} | Nil = nil
        {% end %}
        @[DB::Field(ignore: true)]
        @_cached_{{assoc.id}} : {{klass.id}}? = nil
        @[DB::Field(ignore: true)]
        @_{{assoc.id}}_loaded : Bool = false
      {% end %}

      # Enhanced getter with caching and proper error handling
      def {{assoc.id}} : {% if optional %}{{klass.id}}?{% else %}{{klass.id}}{% end %}
        {% if cache %}
          # The cache answers only while the foreign key is the one it was loaded for
          {% if key_type %}
            if @_{{assoc.id}}_loaded && @_{{assoc.id}}_key == @{{foreign_key.id}}
              cached_value = @_cached_{{assoc.id}}
              {% if optional %}
                return cached_value
              {% else %}
                return cached_value if cached_value
              {% end %}
            end
          {% else %}
            if @_{{assoc.id}}_loaded
              cached_value = @_cached_{{assoc.id}}
              return cached_value if cached_value && cached_value.id == @{{foreign_key.id}}
              {% if optional %}
                return nil if cached_value.nil? && @{{foreign_key.id}}.nil?
              {% end %}
            end
          {% end %}
        {% end %}

        # Return nil if foreign key is not set, is 0, or is nil and association is optional
        {% if optional %}
          return nil if @{{foreign_key.id}}.nil? || @{{foreign_key.id}} == 0
        {% else %}
          if @{{foreign_key.id}}.nil? || @{{foreign_key.id}} == 0
            raise InvalidAssociation.new("Required association {{assoc.id}} foreign key is nil or 0")
          end
        {% end %}

        CQL::ActiveRecord::StrictLoading.check(self, {{assoc.id.stringify}})
        # Safely fetch the associated record
        fk_value = @{{foreign_key.id}}.not_nil!

        result = safe_db_operation do
          {{klass.id}}.on(binding).find?(fk_value)
        end

        {% if !optional %}
          if result.nil?
            raise DB::NoResultsError.new("{{klass.id}} with id #{fk_value} not found")
          end
        {% end %}

        {% if cache %}
          # Cache the result
          @_cached_{{assoc.id}} = result
          @_{{assoc.id}}_loaded = true
          {% if key_type %}@_{{assoc.id}}_key = @{{foreign_key.id}}{% end %}
        {% end %}

        result
      end

      # Enhanced setter with validation and cache invalidation
      def {{assoc.id}}=(record : {% if optional %}{{klass.id}}?{% else %}{{klass.id}}{% end %})
        {% if optional %}
          if record.nil?
            @{{foreign_key.id}} = nil
          {% if autosave %}
          elsif record.new_record?
            # Saved before this record, which then writes its id
            @{{foreign_key.id}} = nil
          {% end %}
          else
            ensure_saved(record)
            @{{foreign_key.id}} = safe_id(record, typeof(record.id!))
          end
        {% else %}
          # For non-optional associations, record cannot be nil
          {% if autosave %}
            # A new parent is saved before this record, which then writes its id
            unless record.new_record?
              ensure_saved(record)
              @{{foreign_key.id}} = safe_id(record, typeof(record.id!))
            end
          {% else %}
            ensure_saved(record)
            @{{foreign_key.id}} = safe_id(record, typeof(record.id!))
          {% end %}
        {% end %}

        {% if cache %}
          # Update cache
          @_cached_{{assoc.id}} = record
          @_{{assoc.id}}_loaded = true
          {% if key_type %}@_{{assoc.id}}_key = @{{foreign_key.id}}{% end %}
        {% end %}

        record
      end

      {% if cache %}
        # :nodoc:
        # Preloads `{{assoc.id}}`, then *rest* on the records it read (see `Preloading`).
        def self._preload_tree_{{assoc.id}}(records : Array(self), rest : Array(Array(Symbol))) : Nil
          targets = _preload_{{assoc.id}}(records)
          CQL::ActiveRecord::Preloading.nested(targets, rest)
        end

        # :nodoc:
        def self._preload_path_{{assoc.id}}(rest : Array(Symbol)) : Array(Symbol)
          CQL::ActiveRecord::Preloading.nested_path(self, :{{assoc.id}}, {{klass.id}}, rest)
        end

        # :nodoc:
        # Reads `{{assoc.id}}` from the rows of an eager load (see `EagerLoading`).
        def self._eager_step_{{assoc.id}} : CQL::ActiveRecord::EagerLoading::Step(self)
          CQL::ActiveRecord::EagerLoading::Collect(self, {{klass.id}}).new(:{{assoc.id}}, false, ->(owner : self, found : Array({{klass.id}})) do
            owner._set_preloaded_{{assoc.id}}(found.first?)
            owner
          end)
        end

        # Loads this association for *records* with one query per *chunk_size* distinct foreign
        # keys (the dialect's bind-parameter limit by default), and returns the distinct targets found.
        def self._preload_{{assoc.id}}(records : Array(self), chunk_size : Int32 = {{klass.id}}.adapter.dialect.max_bind_params - 1) : Array({{klass.id}})
          binding = preload_binding(records)
          strict = records.any?(&.strict_loading?) || nil
          keys = records.compact_map(&.{{foreign_key.id}}).reject(&.==(0))
          found = {} of typeof(keys.first) => {{klass.id}}
          CQL::ActiveRecord::IdChunks.each(keys, chunk_size) do |chunk|
            {{klass.id}}.on(binding).strict_loading(strict).query.where_primary_key(chunk).all.each { |target| found[target.id!] = target }
          end
          records.map! do |record|
            target = record.{{foreign_key.id}}.try { |key| found[key]? }
            record._set_preloaded_{{assoc.id}}(target)
            record
          end
          found.values
        end

        def _set_preloaded_{{assoc.id}}(record : {{klass.id}}?) : Nil
          @_cached_{{assoc.id}} = record
          @_{{assoc.id}}_loaded = true
          {% if key_type %}@_{{assoc.id}}_key = @{{foreign_key.id}}{% end %}
        end
      {% end %}

      # Build a new associated record without saving
      def build_{{assoc.id}}(**attributes) : {{klass.id}}
        safe_db_operation do
          {{klass.id}}.new(**attributes).with_binding(binding)
        end
      end

      # Create and associate a new record
      def create_{{assoc.id}}(**attributes) : {{klass.id}}
        record = build_{{assoc.id}}(**attributes)

        safe_db_operation do
          record.create!
          self.{{assoc.id}} = record
          record
        end
      end

      # Update the associated record
      def update_{{assoc.id}}(**attributes) : {{klass.id}}
        current_record = {{assoc.id}}
        {% if optional %}
          raise AssociationNotFound.new("No {{assoc.id}} to update") if current_record.nil?
        {% end %}

        safe_db_operation do
          record = current_record{% unless optional %}.not_nil!{% end %}
          record.attributes(**attributes)
          record.save!
          record
        end
      end

      # Delete the associated record
      def delete_{{assoc.id}} : Bool
        current_record = {{assoc.id}}
        {% if optional %}
          return false if current_record.nil?
        {% end %}

        result = safe_db_operation do
          record = current_record{% unless optional %}.not_nil!{% end %}
          record_id = safe_id(record, typeof(record.id!))
          {{klass.id}}.on(binding).delete!(record_id).rows_affected > 0
        end

        if result
          {% if optional %}
            @{{foreign_key.id}} = nil
          {% else %}
            # For non-optional associations, we can't set the foreign key to nil
            # So we'll just clear the cache but leave the foreign key as is
          {% end %}
          {% if cache %}
            @_cached_{{assoc.id}} = nil
            @_{{assoc.id}}_loaded = true
            {% if key_type %}@_{{assoc.id}}_key = @{{foreign_key.id}}{% end %}
          {% end %}
        end

        result
      end

      # Clear the association without deleting the record
      def clear_{{assoc.id}}
        {% if optional %}
          @{{foreign_key.id}} = nil
        {% else %}
          # For non-optional associations, we can't clear the foreign key
          # This method shouldn't be used for non-optional associations
          raise InvalidAssociation.new("Cannot clear non-optional association {{assoc.id}}")
        {% end %}
        {% if cache %}
          @_cached_{{assoc.id}} = nil
          @_{{assoc.id}}_loaded = true
          {% if key_type %}@_{{assoc.id}}_key = @{{foreign_key.id}}{% end %}
        {% end %}
      end

      # Reload the association from the database
      {% if cache %}
        def reload_{{assoc.id}} : {% if optional %}{{klass.id}}?{% else %}{{klass.id}}{% end %}
          @_{{assoc.id}}_loaded = false
          @_cached_{{assoc.id}} = nil
          {{assoc.id}}
        end
      {% end %}

      # Check if the association is loaded (for caching)
      {% if cache %}
        def {{assoc.id}}_loaded? : Bool
          @_{{assoc.id}}_loaded
        end
      {% end %}
      {% end %}
    end
  end
end
