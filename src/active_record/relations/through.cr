module CQL::ActiveRecord::Relations
  # `has_many ..., through:` and `has_one ..., through:`: the records an association of an association reaches. The
  # owner's *through* association leads to a model whose *source* association leads to the target, and the target
  # rows are read with one statement:
  #
  # ```sql
  # SELECT tags.* FROM tags WHERE tags.id IN (SELECT taggings.tag_id FROM taggings WHERE taggings.post_id = ?)
  # ```
  #
  # Both associations are found when the program compiles, so a wrong name is a compile error. The through model's
  # default scope (soft deletes) applies to the subquery, the target's to the result, and each target is read once.
  #
  # Over a join model (*through* a has_many, its source a belongs_to), a `has_many ..., through:` also writes:
  # `add_<name>` saves a join row, `remove_<name>` and `clear_<name>` delete them. Their plan is made with `writing`,
  # so calling one on another shape is a compile error.
  module Through
    # The plan of a through association, as a named tuple: the through and target models, the through model's
    # column that names the owner (*filter*) and the one it selects (*select*), the target column matched against
    # it, and procs reading those values from records. Expanded inside the generated methods, where `owner` is the
    # model and every association is declared. Paths as written (`Tagging` inside `module Blog`) are found from the
    # namespace of the model that wrote them, as `Model`'s finished check finds association targets.
    #
    # *writing*: the plan of a writer, which needs a join model: *through* a has_many, *source* its belongs_to.
    macro plan(owner, name, through, source, target, writing = false)
      {% owner_type = owner.resolve %}
      {% target_type = nil %}
      {% target_type_written = target.stringify %}
      {% target_type_global = target_type_written.starts_with?("::") %}
      {% target_type_scopes = target_type_global ? [] of Nil : owner_type.name(generic_args: false).split("::") %}
      {% for depth in (0..target_type_scopes.size) %}
        {% prefix = target_type_scopes[0...(target_type_scopes.size - depth)].map { |part| "::" + part }.join("") %}
        {% target_type = target_type || parse_type(prefix + (target_type_global ? target_type_written : "::" + target_type_written)).resolve? %}
      {% end %}
      {% unless target_type %}
        {% raise "CQL through error in #{owner_type}: `#{name.id}` is declared with #{target_type_written.id}, which names no model." %}
      {% end %}
      {% via = nil %}
      {% for constant in ::CQL::ActiveRecord::AssociationRegistry.constants %}
        {% meta = ::CQL::ActiveRecord::AssociationRegistry.constant(constant).resolve %}
        {% if meta.constant(:OWNER).resolve == owner_type && meta.constant(:ASSOCIATION) == through %}
          {% via = meta %}
        {% end %}
      {% end %}
      {% unless via %}
        {% raise "CQL through error in #{owner_type}: `#{name.id}` goes through `#{through.id}`, but #{owner_type} declares no has_many, has_one or belongs_to association of that name." %}
      {% end %}
      {% if via.constant(:KIND) == :polymorphic %}
        {% raise "CQL through error in #{owner_type}: `#{name.id}` goes through `#{through.id}`, which is polymorphic: its rows are in several tables, so it cannot be gone through." %}
      {% end %}
      {% if via.has_constant?(:AS) && via.constant(:AS) %}
        {% raise "CQL through error in #{owner_type}: `#{name.id}` goes through `#{through.id}`, the side of a polymorphic association (`as:`), which is not supported." %}
      {% end %}
      {% if via.constant(:KIND) == :through %}
        {% raise "CQL through error in #{owner_type}: `#{name.id}` goes through `#{through.id}`, which is itself a through association. Go through a has_many, has_one or belongs_to association." %}
      {% end %}
      {% through_type = nil %}
      {% through_type_written = via.constant(:TARGET).stringify %}
      {% through_type_global = through_type_written.starts_with?("::") %}
      {% through_type_scopes = through_type_global ? [] of Nil : owner_type.name(generic_args: false).split("::") %}
      {% for depth in (0..through_type_scopes.size) %}
        {% prefix = through_type_scopes[0...(through_type_scopes.size - depth)].map { |part| "::" + part }.join("") %}
        {% through_type = through_type || parse_type(prefix + (through_type_global ? through_type_written : "::" + through_type_written)).resolve? %}
      {% end %}
      {% unless through_type %}
        {% raise "CQL through error in #{owner_type}: `#{through.id}` leads to #{through_type_written.id}, which names no model." %}
      {% end %}
      {% candidates = source ? [source.id.stringify] : [name.id.stringify.gsub(/ies$/, "y").gsub(/s$/, ""), name.id.stringify] %}
      {% hop = nil %}
      {% for candidate in candidates %}
        {% for constant in ::CQL::ActiveRecord::AssociationRegistry.constants %}
          {% meta = ::CQL::ActiveRecord::AssociationRegistry.constant(constant).resolve %}
          {% if !hop && meta.constant(:OWNER).resolve == through_type && meta.constant(:ASSOCIATION).id.stringify == candidate %}
            {% hop = meta %}
          {% end %}
        {% end %}
      {% end %}
      {% unless hop %}
        {% raise "CQL through error in #{owner_type}: `#{name.id}` goes through `#{through.id}` (#{through_type}), which has no association named #{candidates.map { |candidate| "`" + candidate + "`" }.join(" or ").id}. Name it with `source:`." %}
      {% end %}
      {% if hop.constant(:KIND) == :polymorphic || (hop.has_constant?(:AS) && hop.constant(:AS)) %}
        {% raise "CQL through error in #{owner_type}: the source `#{hop.constant(:ASSOCIATION).id}` of `#{name.id}` is polymorphic, which is not supported." %}
      {% end %}
      {% if hop.constant(:KIND) == :through %}
        {% raise "CQL through error in #{owner_type}: the source `#{hop.constant(:ASSOCIATION).id}` of `#{name.id}` is itself a through association, which is not supported." %}
      {% end %}
      {% source_type = nil %}
      {% source_type_written = hop.constant(:TARGET).stringify %}
      {% source_type_global = source_type_written.starts_with?("::") %}
      {% source_type_scopes = source_type_global ? [] of Nil : through_type.name(generic_args: false).split("::") %}
      {% for depth in (0..source_type_scopes.size) %}
        {% prefix = source_type_scopes[0...(source_type_scopes.size - depth)].map { |part| "::" + part }.join("") %}
        {% source_type = source_type || parse_type(prefix + (source_type_global ? source_type_written : "::" + source_type_written)).resolve? %}
      {% end %}
      {% unless source_type %}
        {% raise "CQL through error in #{owner_type}: the source `#{through_type}##{hop.constant(:ASSOCIATION).id}` of `#{name.id}` leads to #{source_type_written.id}, which names no model." %}
      {% end %}
      {% unless source_type == target_type %}
        {% raise "CQL through error in #{owner_type}: `#{name.id}` is declared with #{target_type}, but its source `#{through_type}##{hop.constant(:ASSOCIATION).id}` leads to #{source_type}." %}
      {% end %}
      {% if writing && !(via.constant(:KIND) == :has_many && hop.constant(:KIND) == :belongs_to) %}
        {% raise "CQL through error in #{owner_type}: `#{name.id}` has no writers: they add and remove rows of a join model, so `#{through.id}` must be a has_many and its source `#{hop.constant(:ASSOCIATION).id}` a belongs_to." %}
      {% end %}
      {% through_key = through_type.constant(:CQL_PRIMARY_KEY_COLUMN) || :id %}
      {% target_key = target_type.constant(:CQL_PRIMARY_KEY_COLUMN) || :id %}
      {% via_key = via.constant(:FOREIGN_KEY) %}
      {% hop_key = hop.constant(:FOREIGN_KEY) %}
      {% filter = via.constant(:KIND) == :belongs_to ? through_key : via_key %}
      {% filter_getter = via.constant(:KIND) == :belongs_to ? "id" : via_key.id.stringify %}
      {% owner_getter = via.constant(:KIND) == :belongs_to ? via_key.id.stringify : "id" %}
      {% selected = hop.constant(:KIND) == :belongs_to ? hop_key : through_key %}
      {% selected_getter = hop.constant(:KIND) == :belongs_to ? hop_key.id.stringify : "id" %}
      {% target_column = hop.constant(:KIND) == :belongs_to ? target_key : hop_key %}
      {% target_getter = hop.constant(:KIND) == :belongs_to ? "id" : hop_key.id.stringify %}
      {
        through:       {{ through_type }},
        target:        {{ target_type }},
        through_name:  {{ through }},
        source_name:   {{ hop.constant(:ASSOCIATION) }},
        filter:        {{ filter.id.symbolize }},
        selected:      {{ selected.id.symbolize }},
        target_column: {{ target_column.id.symbolize }},
        owner_value:   ->(record : {{ owner_type }}) { record.{{ owner_getter.id }}.try { |value| ::CQL::ActiveRecord::IdChunks.bound(value) } },
        filter_value:  ->(record : {{ through_type }}) { record.{{ filter_getter.id }}.try { |value| ::CQL::ActiveRecord::IdChunks.bound(value) } },
        select_value:  ->(record : {{ through_type }}) { record.{{ selected_getter.id }}.try { |value| ::CQL::ActiveRecord::IdChunks.bound(value) } },
        target_value:  ->(record : {{ target_type }}) { record.{{ target_getter.id }}.try { |value| ::CQL::ActiveRecord::IdChunks.bound(value) } },
      }
    end

    # :nodoc:
    # What `has_many`/`has_one` expand to when given `through:`; *one* for `has_one`.
    macro cql_has_through(name, type, through, source, one)
      {% unless name.is_a?(SymbolLiteral) %}
        {{ raise "CQL through error in #{@type}: association name must be a symbol literal, for example `has_many :tags, Tag, through: :taggings`." }}
      {% end %}
      {% unless through.is_a?(SymbolLiteral) %}
        {{ raise "CQL through error in #{@type}: `through:` for `#{name.id}` must name an association, such as :taggings, got #{through}." }}
      {% end %}
      {% unless source == nil || source.is_a?(SymbolLiteral) %}
        {{ raise "CQL through error in #{@type}: `source:` for `#{name.id}` must name an association, such as :tag, got #{source}." }}
      {% end %}

      module ::CQL::ActiveRecord::AssociationRegistry::{{@type.name.gsub(/::/, "__").id}}__through__{{name.id}}
        KIND = :through
        OWNER = {{@type}}
        TARGET = {{type}}
        ASSOCIATION = {{name}}
        THROUGH = {{through}}
        SOURCE = {{source}}
      end

      # :nodoc:
      def self.cql_through_{{name.id}}_plan
        ::CQL::ActiveRecord::Relations::Through.plan(\{{ @type }}, {{name}}, {{through}}, {{source}}, {{type}})
      end

      # :nodoc:
      def self.cql_through_{{name.id}}_writer_plan
        ::CQL::ActiveRecord::Relations::Through.plan(\{{ @type }}, {{name}}, {{through}}, {{source}}, {{type}}, true)
      end

      # :nodoc:
      # The association names of those steps, which tell two joins apart: `[through, source]`, then *rest*'s.
      def self.cql_through_{{name.id}}_names(rest : Array(Symbol)) : Array(Symbol)
        plan = cql_through_{{name.id}}_plan
        names = [plan[:through_name], plan[:source_name]]
        rest.empty? ? names : names + plan[:target].cql_association_name_path(rest)
      end

      # :nodoc:
      # The join steps of `joins(:{{name.id}})`: the through association, then its source, then *rest* from the target.
      def self.cql_through_{{name.id}}_steps(rest : Array(Symbol))
        plan = cql_through_{{name.id}}_plan
        cql_association_path([plan[:through_name]]) + plan[:through].cql_association_path([plan[:source_name]] + rest)
      end

      {% if one %}
        @[DB::Field(ignore: true)]
        @[JSON::Field(ignore: true)]
        @[YAML::Field(ignore: true)]
        @{{name.id}} : {{type}}? = nil

        @[DB::Field(ignore: true)]
        @[JSON::Field(ignore: true)]
        @[YAML::Field(ignore: true)]
        @{{name.id}}_loaded : Bool = false

        # The {{type}} reached through `{{through.id}}`, read once and kept; nil when there is none (an unsaved
        # owner has none, and nothing is kept for it).
        def {{name.id}} : {{type}}?
          return @{{name.id}} if @{{name.id}}_loaded
          plan = self.class.cql_through_{{name.id}}_plan
          value = plan[:owner_value].call(self)
          return if value.nil?
          ::CQL::ActiveRecord::StrictLoading.check(self, {{name.id.stringify}})
          @{{name.id}} = ::CQL::ActiveRecord::Relations::Through.scope(plan, binding, value).first
          @{{name.id}}_loaded = true
          @{{name.id}}
        end

        # Whether the record was read (or preloaded) and kept.
        def {{name.id}}_loaded? : Bool
          @{{name.id}}_loaded
        end

        # Forgets the kept record and reads it again.
        def reload_{{name.id}} : {{type}}?
          _forget_{{name.id}}_association
          {{name.id}}
        end

        # :nodoc:
        def _forget_{{name.id}}_association : Nil
          @{{name.id}} = nil
          @{{name.id}}_loaded = false
        end

        # :nodoc:
        def _set_preloaded_{{name.id}}(records : Array({{type}})) : Nil
          @{{name.id}} = records.first?
          @{{name.id}}_loaded = true
        end
      {% else %}
        @[DB::Field(ignore: true)]
        @[JSON::Field(ignore: true)]
        @[YAML::Field(ignore: true)]
        @{{name.id}} : ::CQL::ActiveRecord::Queryable::QueryBuilder({{type}})? = nil

        # The {{type}} records reached through `{{through.id}}`, as a relation: chain conditions on it, iterate it
        # (the records are read once and kept), or count it. An unsaved owner has none, and nothing is kept for it.
        def {{name.id}} : ::CQL::ActiveRecord::Queryable::QueryBuilder({{type}})
          if kept = @{{name.id}}
            kept._strict_reads = strict_loading? ? {self.class.name, {{name.id.stringify}}} : nil
            return kept
          end
          plan = self.class.cql_through_{{name.id}}_plan
          value = plan[:owner_value].call(self)
          relation = ::CQL::ActiveRecord::Relations::Through.scope(plan, binding, value)
          # An owner not saved yet reads nothing, so it has nothing to refuse
          unless value.nil?
            relation._strict_reads = strict_loading? ? {self.class.name, {{name.id.stringify}}} : nil
            @{{name.id}} = relation
          end
          relation
        end

        # Forgets the kept records and returns a fresh relation.
        def reload_{{name.id}} : ::CQL::ActiveRecord::Queryable::QueryBuilder({{type}})
          _forget_{{name.id}}_association
          {{name.id}}
        end

        # :nodoc:
        def _forget_{{name.id}}_association : Nil
          @{{name.id}} = nil
        end

        # :nodoc:
        # After a write to the join rows of `{{through.id}}`: every through association over them reads again, and so
        # does the loaded `{{through.id}}` collection (the records it built stay).
        private def _cql_forget_{{through.id}}_joins : Nil
          \{% for constant in ::CQL::ActiveRecord::AssociationRegistry.constants %}
            \{% meta = ::CQL::ActiveRecord::AssociationRegistry.constant(constant).resolve %}
            \{% if meta.constant(:KIND) == :through && meta.constant(:OWNER).resolve == {{@type}} && meta.constant(:THROUGH) == {{through}} %}
              _forget_\{{ meta.constant(:ASSOCIATION).id }}_association
            \{% end %}
          \{% end %}
          @{{through.id}}.try(&._forget_loaded)
        end

        # Links *record* to this record with a row of the join model `{{through.id}}` leads to, unless one links
        # them already; a new *record* is saved first (`save!`), in the same transaction. Returns the record.
        def add_{{name.id}}(record : {{type}}) : {{type}}
          add_{{name.id}}([record]).first
        end

        # Links each of *records*, in one transaction; returns them, saved.
        def add_{{name.id}}(records : Array({{type}})) : Array({{type}})
          plan = self.class.cql_through_{{name.id}}_writer_plan
          owner = ::CQL::ActiveRecord::Relations::Through.owner_value!(plan, self)
          linked = [] of {{type}}
          plan[:through].on(binding).schema.transaction do
            records.each do |record|
              record = record.with_binding(binding)
              record.save! if record.new_record?
              ::CQL::ActiveRecord::Relations::Through.link(plan, binding, owner, record)
              linked << record
            end
          end
          _cql_forget_{{through.id}}_joins
          linked
        end

        # Deletes the join rows that link *record* to this record, whatever the join model's default scope, as
        # `delete_all` does (soft deletes, counter caches and touches included); the record itself stays. Returns
        # whether there was one.
        def remove_{{name.id}}(record : {{type}}) : Bool
          plan = self.class.cql_through_{{name.id}}_writer_plan
          owner = ::CQL::ActiveRecord::Relations::Through.owner_value!(plan, self)
          target = plan[:target_value].call(record)
          return false if target.nil?
          removed = ::CQL::ActiveRecord::Relations::Through.unlink(plan, binding, {plan[:filter] => owner, plan[:selected] => target} of Symbol => DB::Any)
          _cql_forget_{{through.id}}_joins
          removed > 0
        end

        # Deletes every join row of this record, as `remove_{{name.id}}` does; the {{type}} records stay. Returns how
        # many.
        def clear_{{name.id}} : Int64
          plan = self.class.cql_through_{{name.id}}_writer_plan
          owner = ::CQL::ActiveRecord::Relations::Through.owner_value!(plan, self)
          removed = ::CQL::ActiveRecord::Relations::Through.unlink(plan, binding, {plan[:filter] => owner} of Symbol => DB::Any)
          _cql_forget_{{through.id}}_joins
          removed
        end

        # :nodoc:
        def _set_preloaded_{{name.id}}(records : Array({{type}})) : Nil
          @{{name.id}} = nil
          relation = {{name.id}}._inject_loaded(records)
          @{{name.id}} = relation
        end
      {% end %}

      # :nodoc:
      # Preloads `{{name.id}}`, then *rest* on the records it read (see `Preloading`).
      def self._preload_tree_{{name.id}}(records : Array(self), rest : Array(Array(Symbol))) : Nil
        _preload_{{name.id}}(records)
        return if rest.empty?
        {% if one %}
          CQL::ActiveRecord::Preloading.nested(records.compact_map(&.{{name.id}}), rest)
        {% else %}
          CQL::ActiveRecord::Preloading.nested(records.flat_map(&.{{name.id}}.to_a), rest)
        {% end %}
      end

      # :nodoc:
      def self._preload_path_{{name.id}}(rest : Array(Symbol)) : Array(Symbol)
        CQL::ActiveRecord::Preloading.nested_path(self, :{{name.id}}, {{type}}, rest)
      end

      # :nodoc:
      # Preloads `{{name.id}}` for *records*: one statement for the through rows and one for the targets per chunk.
      def self._preload_{{name.id}}(records : Array(self), chunk_size : Int32 = {{type}}.adapter.dialect.max_bind_params - 1) : Nil
        return if records.empty?
        plan = cql_through_{{name.id}}_plan
        grouped = ::CQL::ActiveRecord::Relations::Through.grouped(plan, records, preload_binding(records), chunk_size, {{type}}, records.any?(&.strict_loading?) || nil)
        records.each do |record|
          value = plan[:owner_value].call(record)
          record._set_preloaded_{{name.id}}(value.nil? ? [] of {{type}} : (grouped[value.to_s]? || [] of {{type}}))
        end
      end
    end

    # The value that names *owner* in its join rows; `UnsavedRecord` when it has none yet.
    def self.owner_value!(plan, owner) : DB::Any
      plan[:owner_value].call(owner) ||
        raise BaseRelation::UnsavedRecord.new("#{owner.class} must be saved before records are linked to it through #{plan[:through_name]}")
    end

    # A join row linking the owner named by *owner* to *record*, saved with `save!` (its validations, callbacks,
    # timestamps and counter caches run), unless one links them already (the join model's default scope applies to
    # that check).
    def self.link(plan, binding, owner : DB::Any, record) : Nil
      target = plan[:target_value].call(record) || raise ArgumentError.new("#{record.class} has no id to link")
      values = {plan[:filter] => owner, plan[:selected] => target} of Symbol => DB::Any
      return if plan[:through].on(binding).query.where(values).exists?
      row = plan[:through].from_hash(values).with_binding(binding)
      unless plan[:filter_value].call(row) == owner && plan[:select_value].call(row) == target
        raise ArgumentError.new("#{plan[:through]} cannot hold the keys #{plan[:filter]} and #{plan[:selected]} as #{values}: " \
                                "its properties for them do not take those values")
      end
      row.save!
    end

    # Deletes the join rows matching *condition*, whatever the join model's default scope; the count deleted. A
    # soft-deletable join model, or one that keeps a counter cache or touches a parent, goes through its query, as
    # `Collection#delete_all` does, so its rows are soft-deleted and its parents written.
    def self.unlink(plan, binding, condition : Hash(Symbol, DB::Any)) : Int64
      through = plan[:through]
      if through.responds_to?(:acts_as_paranoid?) || through.cql_writes_parents?
        CQL::ActiveRecord::DefaultScope.skip { through.on(binding).query }.where(condition).delete_all
      else
        through.on(binding).delete.where(condition).commit.rows_affected
      end
    end

    # The target rows of *plan* for an owner whose value is *value*: none when it is nil (an unsaved owner, or an
    # empty belongs_to). The through model's default scope applies to the subquery, the target's to the result.
    def self.scope(plan, binding, value : DB::Any)
      target = plan[:target]
      return target.on(binding).query.none if value.nil?
      owner_condition = plan[:through].table_column(plan[:filter]).in([value] of DB::Any)
      through = plan[:through].on(binding).query.where { owner_condition }.query.clone
      through.select(plan[:selected])
      condition = target.table_column(plan[:target_column]).in(through)
      target.on(binding).query.where { condition }
    end

    # The targets of each of *owners* (models of *target*), keyed by the owner's value as a String: one statement
    # for the through rows and one for the targets per *chunk_size* values. Each owner gets each target once; within
    # a chunk in the order the target query reads them (its default scope's order), chunks in the order their values
    # were first met, so with more than one chunk the order can differ from the reader's.
    def self.grouped(plan, owners : Array, binding, chunk_size : Int32, target : T.class, strict : Bool? = nil) : Hash(String, Array(T)) forall T
      owner_values = owners.compact_map { |owner| plan[:owner_value].call(owner) }.uniq!
      owners_of = {} of String => Set(String)
      selected_values = [] of DB::Any
      CQL::ActiveRecord::IdChunks.each(owner_values, chunk_size) do |values|
        condition = plan[:through].table_column(plan[:filter]).in(values)
        plan[:through].on(binding).query.where { condition }.all.each do |row|
          owner_value = plan[:filter_value].call(row)
          selected = plan[:select_value].call(row)
          next if owner_value.nil? || selected.nil?
          selected_values << selected unless owners_of.has_key?(selected.to_s)
          (owners_of[selected.to_s] ||= Set(String).new) << owner_value.to_s
        end
      end

      grouped = {} of String => Array(T)
      CQL::ActiveRecord::IdChunks.each(selected_values, chunk_size) do |values|
        condition = target.table_column(plan[:target_column]).in(values)
        target.on(binding).strict_loading(strict).query.where { condition }.all.each do |record|
          value = plan[:target_value].call(record)
          next if value.nil?
          owners_of[value.to_s]?.try &.each { |owner_value| (grouped[owner_value] ||= [] of T) << record }
        end
      end
      grouped
    end
  end
end
