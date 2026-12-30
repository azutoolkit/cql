require "./base_relation"

module CQL::ActiveRecord::Relations
  # Enhanced has_one association module with improved type safety,
  # error handling, and performance optimizations.
  #
  # Provides methods to define and manage one-to-one relationships
  # where the foreign key is stored in the associated model.
  module HasOne
    include BaseRelation

    # Define the has_one association with enhanced features
    # - **param** : name (Symbol) - Association name
    # - **param** : kind (Class) - Associated model class
    # - **param** : foreign_key (Symbol) - Foreign key in the associated model (optional)
    # - **param** : dependent (Symbol) - What to do with the associated record (:destroy, :delete, :nullify): when it is
    #   replaced or deleted through the association (default :destroy), and, only when declared, when the parent is deleted
    # - **param** : cache (Bool) - Whether to cache the associated record
    # - **param** : as (Symbol) - The target's polymorphic `belongs_to` this association is the other side of (see
    #   `has_many`'s `as:`); `foreign_type:` names a type column other than `<as>_type`
    # - **param** : inverse_of (Symbol | Bool) - The target's belongs_to back to this model, set on the record the
    #   association reads or builds; found by itself when only one fits, and `false` turns it off
    #
    # **Example**
    # ```
    # class Profile
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :profiles
    #
    #   property account_id : Int64?
    # end
    #
    # class Account
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :accounts
    #
    #   has_one :profile, Profile, foreign_key: :account_id, dependent: :destroy
    # end
    # ```
    macro has_one(name, kind, foreign_key = nil, dependent = nil, cache = true, through = nil, source = nil, as polymorphic_as = nil, foreign_type = nil, inverse_of = nil, autosave = false)
      {% if through %}
        {% if foreign_key || dependent || cache != true || polymorphic_as || foreign_type || inverse_of != nil || autosave != false %}
          {{ raise "CQL has_one error in #{@type}: `#{name.id}` goes through `#{through.id}`, so it takes only `source:` besides the name and type." }}
        {% end %}
        cql_has_through {{name}}, {{kind}}, {{through}}, {{source}}, true
      {% elsif source %}
        {{ raise "CQL has_one error in #{@type}: `source:` for `#{name.id}` names the source of a through association; add `through:` or remove it." }}
      {% elsif foreign_type && !polymorphic_as %}
        {{ raise "CQL has_one error in #{@type}: `foreign_type:` for `#{name.id}` names the type column of a polymorphic association; add `as:` or remove it." }}
      {% elsif polymorphic_as && !polymorphic_as.is_a?(SymbolLiteral) %}
        {{ raise "CQL has_one error in #{@type}: `as:` for `#{name.id}` names the target's polymorphic belongs_to, such as :imageable, got #{polymorphic_as}." }}
      {% else %}
      {% valid_dependents = %w[destroy delete nullify] %}
      {% unless dependent == nil || (dependent.is_a?(SymbolLiteral) && valid_dependents.includes?(dependent.id.stringify)) %}
        {{ raise "CQL has_one error in #{@type}: unsupported dependent option `#{dependent}`. Supported options: #{valid_dependents.join(", ")}." }}
      {% end %}
      {% strategy = dependent || :destroy %}
      {% unless autosave == true || autosave == false %}
        {{ raise "CQL has_one error in #{@type}: `autosave:` for `#{name.id}` is true or false, got #{autosave}." }}
      {% end %}
      {% if autosave && !cache %}
        {{ raise "CQL has_one error in #{@type}: `#{name.id}` autosaves the record it holds, so it needs `cache: true`." }}
      {% end %}

      {% if dependent %}
        apply_on_delete {{name}}
      {% end %}

      # Determine foreign key name if not provided (a symbol literal or the default, as an identifier)
      {% fk = (foreign_key || (polymorphic_as ? "#{polymorphic_as.id}_id" : "#{@type.name.split("::").last.underscore.id}_id")).id %}
      {% ft = polymorphic_as ? (foreign_type || "#{polymorphic_as.id}_type").id : nil %}

      module ::CQL::ActiveRecord::AssociationRegistry::{{@type.name.gsub(/::/, "__").id}}__has_one__{{name.id}}
        KIND = :has_one
        OWNER = {{@type}}
        TARGET = {{kind}}
        ASSOCIATION = {{name}}
        FOREIGN_KEY = :{{fk}}
        AS = {{polymorphic_as}}
        FOREIGN_TYPE = {% if ft %}:{{ft}}{% else %}nil{% end %}
        INVERSE_OF = {{inverse_of}}
      end

      cql_inverse_method {{name}}, {{kind}}, {{fk}}, {{polymorphic_as}}, {{inverse_of}}
      {% if autosave %}
        cql_autosave_has_one {{name}}
      {% end %}

      # :nodoc:
      # *record* pointed at this record (its key, and its type column when polymorphic); returned, since a struct
      # record is passed as a copy.
      def _attach_{{name.id}}(record : {{kind.id}}, parent_id) : {{kind.id}}
        record.{{fk}} = parent_id
        {% if ft %}record.{{ft}} = {{@type}}.polymorphic_name{% end %}
        record
      end

      # :nodoc:
      # *record* pointed at nothing; returned, like `_attach_{{name.id}}`.
      def _detach_{{name.id}}(record : {{kind.id}}) : {{kind.id}}
        record.{{fk}} = nil
        {% if ft %}record.{{ft}} = nil{% end %}
        record
      end

      # :nodoc:
      # Unlinks *record*, saved as `{{name.id}}` of *parent_id*, inside the transaction of the write that replaces it: a
      # rollback links it again in memory too.
      private def _release_{{name.id}}(record : {{kind.id}}, parent_id) : Nil
        {{kind.id}}.on(binding).schema.on_rollback { _attach_{{name.id}}(record, parent_id); nil }
        released = _detach_{{name.id}}(record)
        safe_db_operation { released.save! }
      end

      # :nodoc:
      # Runs the block, which replaces *replaced* with *record*, in one transaction. On a sharded schema it is opened on
      # the record's shard; when that is not known, or the replaced record lives on another, no transaction can hold
      # both writes and each runs on its own.
      private def _replacing_{{name.id}}(replaced : {{kind.id}}?, record : {{kind.id}}, &) : Nil
        schema = {{kind.id}}.on(binding).schema
        if schema.source.is_a?(CQL::ShardedSource)
          shard = record.record_shard
          if shard.nil? || (replaced && replaced.record_shard != shard)
            yield
          else
            {{kind.id}}.cql_on_shard(shard) { schema.atomically { yield } }
          end
        else
          schema.atomically { yield }
        end
      end

      # Cache variables (if caching enabled)
      {% if cache %}
        @[DB::Field(ignore: true)]
        @_cached_{{name.id}} : {{kind.id}}? = nil
        @[DB::Field(ignore: true)]
        @_{{name.id}}_loaded : Bool = false
      {% end %}

      # Enhanced getter with caching and proper error handling
      def {{name.id}} : {{kind.id}}?
        {% if cache %}
          # Return cached value if already loaded
          return @_cached_{{name.id}} if @_{{name.id}}_loaded
        {% end %}

        # Ensure we have a valid ID
        return nil if id.nil?

        CQL::ActiveRecord::StrictLoading.check(self, {{name.id.stringify}})
        parent_id = safe_id(self, Pk)

        result = safe_db_operation do
          {{kind.id}}.on(binding).find_by({{fk}}: CQL::ActiveRecord::IdChunks.bound(parent_id){% if ft %}, {{ft}}: {{@type}}.polymorphic_name{% end %})
        end.try { |found| _inverse_{{name.id}}(found) }

        {% if cache %}
          # Cache the result
          @_cached_{{name.id}} = result
          @_{{name.id}}_loaded = true
        {% end %}

        result
      end

      # Enhanced setter with validation and cache invalidation
      def {{name.id}}=(record : {{kind.id}}?)
        if record.nil?
          # Clear existing association
          current = {{name.id}}
          # A record never saved, or held for a new owner (autosave), is only let go
          if current && !current.new_record?{% if autosave %} && !new_record?{% end %}
            current = _detach_{{name.id}}(current)
            safe_db_operation { current.save! }
          end
        {% if autosave %}
        elsif new_record?
          # Saved after this record, pointed at its new id
          record = _inverse_{{name.id}}(record.with_binding(binding))
        {% end %}
        else
          record = record.with_binding(binding)
          parent_id = safe_id(self, Pk)

          existing = {{name.id}}
          replaced = existing if existing && !existing.new_record? && existing.id != record.id

          # Set the new association
          record = _inverse_{{name.id}}(_attach_{{name.id}}(record, parent_id))
          saved = false
          {% if autosave %}
            # Held before it is saved, and this record marked as saving its own, so the save does not come back to
            # save this record or the record held before
            held, loaded = @_cached_{{name.id}}, @_{{name.id}}_loaded
            @_cached_{{name.id}} = record
            @_{{name.id}}_loaded = true
            autosaving = @_cql_autosaving
            @_cql_autosaving = true
            begin
              # One transaction: a record that cannot be saved leaves the one it replaces linked
              _replacing_{{name.id}}(replaced, record) do
                _release_{{name.id}}(replaced, parent_id) if replaced
                safe_db_operation { record.save! }
                saved = true
              end
            ensure
              @_cql_autosaving = autosaving
              # A record that was not saved is not held: the next save would try it again
              @_cached_{{name.id}}, @_{{name.id}}_loaded = held, loaded unless saved
            end
          {% else %}
            # One transaction: a record that cannot be saved leaves the one it replaces linked
            _replacing_{{name.id}}(replaced, record) do
              _release_{{name.id}}(replaced, parent_id) if replaced
              safe_db_operation { record.save! }
              saved = true
            end
          {% end %}
          # A callback's `DB::Rollback`, which the transaction swallowed, is the caller's to see
          raise DB::Rollback.new unless saved
        end

        {% if cache %}
          # Update cache
          @_cached_{{name.id}} = record
          @_{{name.id}}_loaded = true
        {% end %}

        record
      end

      {% if cache %}
        # :nodoc:
        # Preloads `{{name.id}}`, then *rest* on the records it read (see `Preloading`).
        def self._preload_tree_{{name.id}}(records : Array(self), rest : Array(Array(Symbol))) : Nil
          _preload_{{name.id}}(records)
          \{% if {{kind.id}}.has_method?({{fk.stringify}}) %}
            CQL::ActiveRecord::Preloading.nested(rest.empty? ? [] of {{kind.id}} : records.compact_map(&.{{name.id}}), rest)
          \{% end %}
        end

        # :nodoc:
        def self._preload_path_{{name.id}}(rest : Array(Symbol)) : Array(Symbol)
          CQL::ActiveRecord::Preloading.nested_path(self, :{{name.id}}, {{kind.id}}, rest)
        end

        # :nodoc:
        # Reads `{{name.id}}` from the rows of an eager load (see `EagerLoading`): an owner joined to several
        # targets gets the first, as the lazy reader gets an arbitrary one. Since it can join several rows, a limit
        # counts owners as for a has_many.
        def self._eager_step_{{name.id}} : CQL::ActiveRecord::EagerLoading::Step(self)
          CQL::ActiveRecord::EagerLoading::Collect(self, {{kind.id}}).new(:{{name.id}}, true, ->(owner : self, found : Array({{kind.id}})) do
            owner._set_preloaded_{{name.id}}(found.first?)
            owner
          end)
        end

        # Loads this association for *records* with one query per *chunk_size* parent ids (the
        # dialect's bind-parameter limit by default). Like the lazy reader, a parent with several
        # children gets an arbitrary one. Keys are compared as strings, so the child's foreign key
        # type need not match the parent's primary key type.
        def self._preload_{{name.id}}(records : Array(self), chunk_size : Int32 = {{kind.id}}.adapter.dialect.max_bind_params - 1) : Nil
          binding = preload_binding(records)
          strict = records.any?(&.strict_loading?) || nil
          \{% if {{kind.id}}.has_method?({{fk.stringify}}) %}
            found = {} of String => {{kind.id}}
            CQL::ActiveRecord::IdChunks.each(records.compact_map(&.id), chunk_size) do |ids|
              {{kind.id}}.on(binding).strict_loading(strict).where({:{{fk}} => ids{% if ft %}, :{{ft}} => {{@type}}.polymorphic_name{% end %}}).all.each do |child|
                child.{{fk}}.try { |key| found[key.to_s] ||= child }
              end
            end
            records.map! do |record|
              id = record.id
              record._set_preloaded_{{name.id}}(found[id.to_s]?) unless id.nil?
            record
            end
          \{% else %}
            raise ArgumentError.new("Cannot preload {{name.id}}: {{kind.id}} has no {{fk}} attribute")
          \{% end %}
        end

        def _set_preloaded_{{name.id}}(record : {{kind.id}}?) : Nil
          @_cached_{{name.id}} = record.try { |found| _inverse_{{name.id}}(found) }
          @_{{name.id}}_loaded = true
        end
      {% end %}

      # Build a new associated record without saving{% if autosave %}: it is held, and saved with this record (which
      # may be new itself){% end %}
      def build_{{name.id}}(**attributes) : {{kind.id}}
        {% if autosave %}
          record = {{kind.id}}.new(**attributes).with_binding(binding)
          record = new_record? ? _inverse_{{name.id}}(record) : _inverse_{{name.id}}(_attach_{{name.id}}(record, id!))
          @_cached_{{name.id}} = record
          @_{{name.id}}_loaded = true
          record
        {% else %}
          parent_id = safe_id(self, Pk)

          safe_db_operation do
            record = {{kind.id}}.new(**attributes).with_binding(binding)
            _inverse_{{name.id}}(_attach_{{name.id}}(record, parent_id))
          end
        {% end %}
      end

      # Creates and associates a new record; the one it replaces is destroyed, deleted or unlinked, per `dependent:`, in
      # the same transaction, so a record that cannot be created leaves it as it was.
      def create_{{name.id}}(**attributes) : {{kind.id}}
        # Inserts at once, so this record must be saved (UnsavedRecord otherwise), with or without autosave
        parent_id = safe_id(self, Pk)
        existing = {{name.id}}
        {% if cache %}
          held, loaded = @_cached_{{name.id}}, @_{{name.id}}_loaded
        {% end %}
        created = nil.as({{kind.id}}?)
        begin
          # A record held but never saved is only let go
          replaced = existing if existing && !existing.new_record?
          built = build_{{name.id}}(**attributes)
          _replacing_{{name.id}}(replaced, built) do
            if replaced
              case {{strategy}}
              when :destroy
                safe_db_operation { replaced.delete! }
              when :delete
                safe_db_operation { {{kind.id}}.on(binding).delete!(replaced.id!) }
              when :nullify
                _release_{{name.id}}(replaced, parent_id)
              end
            end

            safe_db_operation { built.create! }
            created = built
          end
        {% if cache %}
        ensure
          # Building holds the new record when it autosaves: one that was not created is not held
          @_cached_{{name.id}}, @_{{name.id}}_loaded = held, loaded unless created
        {% end %}
        end
        record = created || raise DB::Rollback.new

        {% if cache %}
          @_cached_{{name.id}} = record
          @_{{name.id}}_loaded = true
        {% end %}

        record
      end

      # Update the associated record
      def update_{{name.id}}(**attributes) : {{kind.id}}
        current_record = {{name.id}}
        raise AssociationNotFound.new("No {{name.id}} to update") if current_record.nil?

        safe_db_operation do
          current_record.update!(**attributes)
          current_record
        end
      end

      # Delete the associated record based on dependent strategy
      def delete_{{name.id}} : Bool
        current_record = {{name.id}}
        return false if current_record.nil?

        result = case {{strategy}}
        when :destroy
          safe_db_operation do
            current_record.delete!
            true
          end
        when :delete
          safe_db_operation do
            {{kind.id}}.on(binding).delete!(current_record.id!).rows_affected > 0
          end
        when :nullify
          safe_db_operation do
            current_record = _detach_{{name.id}}(current_record)
            current_record.save!
            true
          end
        else
          raise ArgumentError.new("Invalid dependent option: {{strategy}}")
        end

        {% if cache %}
          if result
            @_cached_{{name.id}} = nil
            @_{{name.id}}_loaded = true
          end
        {% end %}

        result
      end

      # Clear the association without deleting the record (nullify foreign key)
      def clear_{{name.id}} : Bool
        current_record = {{name.id}}
        return false if current_record.nil?

        safe_db_operation do
          current_record = _detach_{{name.id}}(current_record)
          current_record.save!
        end

        {% if cache %}
          @_cached_{{name.id}} = nil
          @_{{name.id}}_loaded = true
        {% end %}

        true
      end

      # Reload the association from the database
      {% if cache %}
        # :nodoc:
        # Forgets the cached record; `clear_association_caches` calls it.
        def _forget_{{name.id}}_association : Nil
          @_cached_{{name.id}} = nil
          @_{{name.id}}_loaded = false
        end

        def reload_{{name.id}} : {{kind.id}}?
          @_{{name.id}}_loaded = false
          @_cached_{{name.id}} = nil
          {{name.id}}
        end
      {% end %}

      # Check if the association is loaded (for caching)
      {% if cache %}
        def {{name.id}}_loaded? : Bool
          @_{{name.id}}_loaded
        end
      {% end %}

      # Applies the `dependent:` strategy to the associated record in the database, ignoring the cache, and to those the
      # target's `default_scope` or soft-delete filter hides; `delete!` calls it when `dependent:` is declared
      def handle_{{name.id}}_dependency : Nil
        {% if cache %}
          _forget_{{name.id}}_association
        {% end %}
        _dependents_{{name.id}}.each do |record|
          {% if strategy == :destroy %}
            destroy_dependent(record, {{name}})
          {% elsif strategy == :delete %}
            safe_db_operation { {{kind.id}}.on(binding).delete!(record.id!) }
          {% else %}
            safe_db_operation { _detach_{{name.id}}(record).save! }
          {% end %}
        end
      end

      # :nodoc:
      # The record `{{name.id}}` reads and every one hidden from it. Of several it could read, the others stay, as they
      # are not this association's.
      private def _dependents_{{name.id}} : Array({{kind.id}})
        return [] of {{kind.id}} if id.nil?
        keys = { {{fk}}: CQL::ActiveRecord::IdChunks.bound(safe_id(self, Pk)){% if ft %}, {{ft}}: {{@type}}.polymorphic_name{% end %} }
        target = {{kind.id}}.on(binding)
        safe_db_operation do
          records = target.unscoped.where(**keys).all
          if records.size > 1
            read = target.find_by(**keys).try(&.id)
            shown = target.where(**keys).all.map(&.id)
            records.reject! { |record| record.id != read && shown.includes?(record.id) }
          end
          records.map { |record| _inverse_{{name.id}}(record) }
        end
      end
      {% end %}
    end
  end
end
