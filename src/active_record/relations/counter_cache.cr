module CQL::ActiveRecord::Relations
  # A count of a parent's children kept in a column of the parent: `belongs_to :post, Post, counter_cache: true`
  # adds one to `posts.comments_count` when a comment is inserted, subtracts one when it is destroyed, and moves one
  # when an update changes a comment's `post_id`. Each change is one `UPDATE posts SET comments_count =
  # COALESCE(comments_count, 0) + ?` by key (no scopes), in the transaction of the write, so concurrent writers do not
  # lose counts. It also raises the parent's lock version, if it has one.
  #
  # Counted: every insert of a record (`save`, `create!`, a collection's `create` and `<<`), every update of one
  # (`save`, `update!`, `Model.update!(id, ...)`), and every destroy that runs the destroy callbacks (`delete!`,
  # `force_delete!`, a relation's and a collection's `delete`/`delete_all`). A soft-deletable child counts while it is
  # not deleted: a soft delete subtracts, `restore!` adds back. Not counted, as they write rows without loading
  # records: `update_all`, `update_columns`, `insert_all`/`upsert_all`, `Model.delete!(id)`, `Model.delete_by!`,
  # `Model.delete_all`, a collection's `nullify_all` and `ids=`, `restore_all`. `Parent.reset_counters(id,
  # :children_count)` counts again.
  module CounterCache
    macro included
      {% verbatim do %}
        macro finished
          {% owner = @type %}
          # Columns of this model other models count in, and this model's own counted belongs_to
          {% parents = [] of Nil %}
          {% counted = [] of Nil %}
          {% for constant in ::CQL::ActiveRecord::AssociationRegistry.constants %}
            {% meta = ::CQL::ActiveRecord::AssociationRegistry.constant(constant).resolve %}
            {% if meta.constant(:KIND) == :belongs_to && meta.constant(:COUNTER_CACHE) %}
              {% child = meta.constant(:OWNER).resolve %}
              {% written = meta.constant(:TARGET).stringify %}
              {% scopes = written.starts_with?("::") ? [] of Nil : child.name(generic_args: false).split("::") %}
              {% parent = nil %}
              {% for depth in (0..scopes.size) %}
                {% prefix = scopes[0...(scopes.size - depth)].map { |scope| "::" + scope }.join("") %}
                {% parent = parent || parse_type(prefix + (written.starts_with?("::") ? written : "::" + written)).resolve? %}
              {% end %}
              {% if parent == owner %}
                {% parents << {meta.constant(:COUNTER_CACHE), child, meta.constant(:FOREIGN_KEY)} %}
              {% end %}
              {% if child == owner %}
                {% counted << {meta.constant(:FOREIGN_KEY), parent, meta.constant(:COUNTER_CACHE)} %}
              {% end %}
            {% end %}
          {% end %}

          # :nodoc:
          # Whether a `belongs_to` of this model keeps a counter cache, so its writes also update the parent.
          def self.cql_counter_caches? : Bool
            {{ !counted.empty? }}
          end

          # :nodoc:
          # Adds *by* to every counter cache this record counts in (an insert, a restore).
          def _cql_counter_caches_add(by : Int64) : Nil
            {% for entry in counted %}
              @{{ entry[0].id }}.try { |key| {{ entry[1] }}.on(binding).update_counter_ids([CQL::ActiveRecord::IdChunks.bound(key)], { {{ entry[2] }} => by }) }
            {% end %}
          end

          # :nodoc:
          # Runs the update of row *id* in the block, which writes *written*: where it changes a counted foreign key,
          # the old parent loses one and the new gains one, in the same transaction. The old key is read (locked
          # where the database can) before the write.
          def self.cql_counting_update(binding : CQL::Binding?, id, written : Hash(Symbol, DB::Any), & : -> T) : T forall T
            {% if counted.empty? %}
              yield
            {% else %}
              return yield unless {{ counted.map { |entry| "written.has_key?(#{entry[0]})" }.join(" || ").id }}
              result = nil.as(T?)
              done = false
              model = on(binding)
              model.schema.atomically do
                rows = model.unscoped.where_primary_key(id)
                rows = rows.with_query(&.lock) if model.schema.dialect.supports_row_locks?
                {% for entry, index in counted %}
                  stored_{{ index }} = written.has_key?({{ entry[0] }}) ? rows.pluck { |columns| columns.{{ entry[0].id }} }.first?.try { |key| CQL::ActiveRecord::IdChunks.bound(key) } : nil
                {% end %}
                # A soft-deleted row was subtracted when it was deleted: moving its key moves no count
                {% if owner.methods.any? { |method| method.name == "deleted?" } %}
                  live = rows.pluck { |columns| columns.deleted_at }.first?.nil?
                {% else %}
                  live = true
                {% end %}
                result = yield
                done = true
                {% for entry, index in counted %}
                  if live && written.has_key?({{ entry[0] }}) && stored_{{ index }} != written[{{ entry[0] }}]
                    CQL::ActiveRecord::Relations::CounterCache.move({{ entry[1] }}.on(binding), {{ entry[2] }}, stored_{{ index }}, written[{{ entry[0] }}])
                  end
                {% end %}
              end
              raise CQL::Error.new("#{self}: the update of #{id} did not finish") unless done
              result.as(T)
            {% end %}
          end

          # :nodoc:
          def self.cql_counter_cache_columns? : Bool
            {{ !parents.empty? }}
          end

          # :nodoc:
          def self.cql_counter_cache_column?(name : Symbol) : Bool
            {% if parents.empty? %}
              false
            {% else %}
              {{ parents.map { |entry| "name == #{entry[0]}" }.join(" || ").id }}
            {% end %}
          end

          {% unless parents.empty? %}
            # Sets each counter cache column named in *columns* (such as `:comments_count`) on the row with *id* to
            # the number of children that count in it now (a soft-deleted child does not), in one transaction: for
            # counts that writes without callbacks left behind. Raises `ArgumentError` for a column no
            # `belongs_to ..., counter_cache:` keeps.
            def self.reset_counters(id : Pk, *columns : Symbol) : Nil
              model = on(nil)
              model.schema.atomically do
                columns.each do |column|
                  case column
                  {% for entry in parents %}
                    when {{ entry[0] }}
                      children = CQL::ActiveRecord::DefaultScope.skip { {{ entry[1] }}.query }
                      children = children.where({:deleted_at => nil.as(DB::Any)}) if {{ entry[1] }}.responds_to?(:acts_as_paranoid?)
                      count = children.where({{ entry[2].id }}: id).count
                      model.update_ids([CQL::ActiveRecord::IdChunks.bound(id)], { {{ entry[0] }} => count.as(DB::Any) })
                  {% end %}
                  else
                    raise ArgumentError.new("#{self} has no counter cache #{column.inspect}. Counter caches: #{({{ parents.map { |entry| entry[0] } }} of Symbol).join(", ")}")
                  end
                end
              end
            end
          {% end %}
        end
      {% end %}
    end

    # :nodoc:
    # Takes one from *before*'s row and adds one to *after*'s (either may be nil), in key order, so two moves in
    # opposite directions lock the rows in the same order.
    def self.move(parent, column : Symbol, before : DB::Any, after : DB::Any) : Nil
      changes = [{before, -1_i64}, {after, 1_i64}].reject(&.[0].nil?).sort_by!(&.[0].to_s)
      changes.each { |(key, by)| parent.update_counter_ids([key], {column => by}) }
    end

    # :nodoc:
    # *attrs* without this model's counter cache columns: an update never writes them, so a record loaded before a
    # child was added cannot put back the old count. `update_counters` and `reset_counters` change them.
    def without_counter_caches(attrs : Hash(Symbol, DB::Any)) : Hash(Symbol, DB::Any)
      return attrs unless self.class.cql_counter_cache_columns?
      attrs.reject { |name, _| self.class.cql_counter_cache_column?(name) }
    end

    # :nodoc:
    macro cql_counter_cache(assoc, klass, foreign_key, column)
      @[DB::Field(ignore: true)]
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_cql_counted : Bool = true

      before_destroy :_cql_count_{{assoc.id}}_live
      after_destroy :_cql_count_{{assoc.id}}_destroyed

      # A soft-deleted row was subtracted when it was deleted; a force delete of it must not subtract again.
      private def _cql_count_{{assoc.id}}_live : Bool
        record = self # responds_to? narrows a variable, not self
        @_cql_counted = !(record.responds_to?(:deleted?) && record.deleted?)
        true
      end

      private def _cql_count_{{assoc.id}}_destroyed : Nil
        return unless @_cql_counted
        @{{foreign_key.id}}.try { |key| {{klass.id}}.on(binding).update_counter_ids([CQL::ActiveRecord::IdChunks.bound(key)], { {{column}} => -1_i64 }) }
      end
    end
  end
end
