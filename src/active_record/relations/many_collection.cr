require "./base_relation"
require "./collection"

module CQL
  module ActiveRecord::Relations
    # Enhanced collection class for many-to-many relationships with improved
    # type safety, error handling, and performance optimizations.
    #
    # A many-to-many association occurs when multiple records of one
    # model can be associated with multiple records of another model,
    # and vice versa. This requires a join table (or junction table)
    # to store the relationships between the records of the two models.
    #
    # **Example**
    # ```
    # class Movie
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :movies
    #
    #   property title : String = ""
    #   many_to_many :actors, Actor, join_through: MoviesActor
    #
    #   def initialize(@title : String = "")
    #   end
    # end
    #
    # class Actor
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :actors
    #
    #   property name : String = ""
    #
    #   def initialize(@name : String = "")
    #   end
    # end
    #
    # class MoviesActor
    #   include CQL::ActiveRecord::Model(Int64)
    #   db_context AcmeDB, :movies_actors
    #
    #   property movie_id : Int64?
    #   property actor_id : Int64?
    #
    #   def initialize(@movie_id : Int64? = nil, @actor_id : Int64? = nil)
    #   end
    # end
    #
    # movie = Movie.create!(title: "The Matrix")
    # movie.actors.create(name: "Keanu Reeves")
    # movie.actors.size # => 1
    # ```
    class ManyCollection(Target, Through, Pk) < Collection(Target, Pk)
      @through_table : Symbol
      @dependent : Symbol = :nullify
      @validate : Bool = true

      # Initialize the many-to-many association collection class
      # - **param** : key (Symbol) - The key for the parent record
      # - **param** : id (Pk?) - The id value for the parent record; nil for an owner not saved yet (autosave)
      # - **param** : target_key (Symbol) - The key for the associated record
      # - **param** : cascade (Bool) - Delete associated records (deprecated, use dependent)
      # - **param** : query (CQL::Query) - Query object
      # - **param** : dependent (Symbol) - Dependency handling strategy
      # - **param** : validate (Bool) - Whether to validate records
      # - **param** : autosave (Bool) - Whether to automatically save records
      # - **return** : ManyCollection
      def initialize(
        @key : Symbol,                  # movie_id
        id : Pk?,                       # movie id value; nil for an owner not saved yet (autosave)
        @target_key : Symbol,           # actor_id
        @cascade : Bool = false,        # delete associated records (deprecated)
        query : CQL::Query? = nil,      # base query; scoped through the join table on first use
        @dependent : Symbol = :nullify, # dependency strategy
        @validate : Bool = true,        # validate records
        @autosave : Bool = false,       # autosave records
        binding : CQL::Binding? = nil,
      )
        # Handle legacy cascade parameter with deprecation warning
        if @cascade
          Relations::Log.warn { "DEPRECATION WARNING: The 'cascade' parameter is deprecated and will be removed in v1.0.0. Use 'dependent: :destroy' instead." }
          @dependent = :destroy if @dependent == :nullify
        end

        # Initialize parent with auto_load: false to prevent loading in base initializer
        # The cascade flag was handled above; passing it on would log the warning a second time
        super(@key, id, false, query, auto_load: false, dependent: @dependent, binding: binding, autosave: @autosave)
        @through_table = Through.table
        @records = [] of Target
      end

      # Scopes to the targets the parent's join rows list, with a subquery rather than a join so the
      # join table's columns (its `id` above all) never reach the targets; the caller's query is
      # never mutated.
      protected def scope_to_parent(query : CQL::Query) : CQL::Query
        condition = associated_targets
        query.clone.where { condition }
      end

      # Adds an existing record to the association.
      # Creates the association in the join table.
      # Raises `UnsavedRecord` for a new record, or a new owner; with `autosave: true` such a record waits in `built`
      # for the owner's next save instead.
      # - **param** : record (Target)
      # - **return** : self
      def <<(record : Target)
        record = record.with_binding(binding)
        # With autosave a new owner or a new record is linked by the owner's next save
        if @autosave && (@id.nil? || record.new_record?)
          @built << record unless @built.any? { |held| queued_same?(held, record) || ((key = record.id) && held.id == key) }
          return self
        end
        ensure_saved(record)
        target_id = target_record_id(record)

        # Create join table record to establish association
        safe_db_operation do
          Through.on(binding).find_or_create_by({@key => bound_id(owner_id), @target_key => bound_id(target_id)})
        end

        # Add to the loaded records unless a reload would hide it (a soft-deleted record)
        if @loaded && record.persisted? && !includes?(record)
          @records << record
        end

        self
      end

      # Create a new target record with given attributes and associate it
      # - **param** : attributes (Hash | NamedTuple)
      # - **return** : Target
      # - **raise** : RelationError on creation failure
      def create(**attributes)
        owner_id
        create(safe_db_operation { Target.new(**attributes).with_binding(binding) })
      end

      # Associates an existing or new target record with the parent record.
      # Creates the association in the join table. If the target record is new,
      # it's created first.
      # - **param** : record (Target) - The record to associate (can be new or persisted)
      # - **return** : Target - The associated (and possibly created) record
      # - **raise** : RelationError on creation failure
      def create(record : Target)
        record = record.with_binding(binding)
        owner_id # a new owner raises before the target is written
        # A soft-deleted record has an id but is not `persisted?`; only a new one is inserted
        safe_db_operation { record.create! } if record.new_record?

        target_id = target_record_id(record)

        # Create the association in the join table
        safe_db_operation do
          Through.on(binding).find_or_create_by({@key => bound_id(owner_id), @target_key => bound_id(target_id)})
        end

        # Add to the loaded records unless a reload would hide it (a soft-deleted record)
        if @loaded && record.persisted? && !includes?(record)
          @records << record
        end

        record
      end

      # Deletes the association for the given record.
      # For many-to-many relationships, this only removes the join table record.
      # - **param** : record (Target)
      # - **return** : Target? - The record if association was removed, nil otherwise
      def delete(record : Target) : Target?
        # A record waiting for the owner's save (autosave) is only taken out of the queue
        if @autosave && (@id.nil? || record.new_record?) && (index = @built.index { |held| queued_same?(held, record) })
          return @built.delete_at(index)
        end
        record.check_writable!("delete") if @dependent.in?(:destroy, :delete_all)
        record = record.with_binding(binding)
        record_id = target_record_id(record)
        success = delete(record_id)
        success ? record : nil
      end

      # Deletes the association for the record with the given ID.
      # For many-to-many relationships, this removes the join table record
      # and handles the target record based on the dependent strategy.
      # - **param** : id (Pk)
      # - **return** : Target? - The target record if association was removed, nil otherwise
      def delete(id : Int | String | UUID) : Target?
        return unlink(id) unless @dependent.in?(:destroy, :delete_all)
        unlinked = nil
        all_or_none { unlinked = unlink(id) }
        unlinked
      end

      private def unlink(id : Int | String | UUID) : Target?
        record_to_remove = @records.find { |record| record.id == id } if @loaded

        # Delete the association record from the join table
        rows_affected = safe_db_operation do
          CQL::Delete
            .new(Through.on(binding).schema)
            .from(@through_table)
            .where({@key => bound_id(owner_id), @target_key => bound_id(id)})
            .commit
            .rows_affected
        end

        deleted_target_record = nil

        if rows_affected > 0
          # Handle target record based on dependent strategy
          case @dependent
          when :destroy
            # Destroy the target record (with callbacks)
            deleted_target_record = record_to_remove || safe_db_operation { Target.on(binding).find?(id) }
            if deleted_target_record
              safe_db_operation { deleted_target_record.delete! }
            end
          when :delete_all
            # Delete the target record (without callbacks)
            deleted_target_record = record_to_remove || safe_db_operation { Target.on(binding).find?(id) }
            if deleted_target_record
              safe_db_operation { Target.on(binding).delete!(id) }
            end
          else
            # For :nullify or default, just preserve the target record
            deleted_target_record = record_to_remove || safe_db_operation { Target.on(binding).find?(id) }
          end

          # Remove from internal array if it was loaded
          if @loaded && record_to_remove
            @records.delete(record_to_remove)
          end

          deleted_target_record
        end
      end

      # Clears all associated records from the parent record.
      # Removes associations from the join table and handles target records
      # based on the dependent strategy.
      # - **return** : self
      def clear
        case @dependent
        when :destroy
          clear_with_destroy
        when :delete_all
          clear_with_delete
        else
          clear_join_records
        end

        # Clear internal state
        @records.clear if @loaded
        self
      end

      # Clear associations and destroy target records
      def clear_with_destroy
        if @dependent == :destroy
          # Get target records before clearing associations
          target_records = all.dup

          # Clear join table associations and destroy the targets, all or none
          all_or_none do
            clear_join_records
            target_records.each { |record| safe_db_operation { record.delete! } }
          end
        else
          clear_join_records
        end

        # Clear internal state since associations are gone
        @records.clear if @loaded
        self
      end

      # Clear associations and delete target records (without callbacks)
      def clear_with_delete
        if @dependent == :delete_all
          # Get target IDs before clearing associations
          target_ids = @loaded ? @records.compact_map(&.id) : ids

          # Clear join table associations and delete the targets, all or none
          all_or_none do
            clear_join_records
            delete_targets(target_ids)
          end
        else
          clear_join_records
        end

        # Clear internal state since associations are gone
        @records.clear if @loaded
        self
      end

      # Deletes the target rows with one DELETE per chunk of ids, without callbacks. Soft-deletable
      # targets go through `Target.on(binding).query.where_primary_key(...).delete_all` instead: their default
      # scope leaves those already soft deleted alone, and the others run their destroy callbacks if
      # they declare any.
      private def delete_targets(target_ids : Array) : Nil
        if Target.responds_to?(:acts_as_paranoid?)
          CQL::ActiveRecord::IdChunks.each(target_ids, Target.adapter.dialect.max_bind_params - 1) do |chunk|
            safe_db_operation { CQL::ActiveRecord::DefaultScope.skip { Target.on(binding).query }.where_primary_key(chunk).delete_all }
          end
        else
          safe_db_operation { Target.on(binding).delete_ids(target_ids) }
        end
      end

      # Clear only the join table records (preserve target records)
      def clear_join_records
        delete_all
        self
      end

      # Unlinks every associated record by deleting this parent's join rows.
      # The records themselves stay, since they may belong to other parents;
      # `clear` with `dependent: :delete_all` or `:destroy` removes them too.
      # - **return** : Int64 - Number of join rows deleted
      def delete_all : Int64
        rows_affected = safe_db_operation do
          CQL::Delete
            .new(Through.on(binding).schema)
            .from(@through_table)
            .where({@key => bound_id(owner_id)})
            .commit
            .rows_affected
        end

        @records.clear if @loaded
        rows_affected
      end

      # The link lives in the join table, so nullifying it deletes the join rows
      # (same as `delete_all`).
      # - **return** : Int64 - Number of join rows deleted
      def nullify_all : Int64
        delete_all
      end

      # Build a new target record but don't save it or create association
      # - **param** : attributes (Hash | NamedTuple)
      # - **return** : Target
      def build(**attributes) : Target
        record = safe_db_operation do
          Target.new(**attributes).with_binding(binding)
        end
        @built << record if @autosave
        record
      end

      # :nodoc:
      # The owner's save (`many_to_many ..., autosave: true`): points the collection at *saved_id*, then yields each
      # record built or added with `<<` (the block saves it if it must and answers whether that worked and the
      # record) and links it with a join row, then yields each loaded record. Stops at the first that was not saved.
      # When *schema*'s transaction commits, the linked records join the loaded ones; when it rolls back, the
      # collection is put back as it was.
      def _autosave(schema : CQL::Schema, saved_id : Pk, & : Target -> {Bool, Target}) : Bool
        return true if @id == saved_id && @built.empty? && @records.empty?
        before = {@id, @scoped_query, @built.dup, @records.dup}
        schema.on_rollback { @id, @scoped_query, @built, @records = before }
        @id = saved_id
        @scoped_query = nil
        @built.each_with_index do |record, index|
          saved, @built[index] = yield record
          return false unless saved
          link_record(@built[index])
        end
        @records.each_with_index do |record, index|
          saved, @records[index] = yield record
          return false unless saved
        end
        schema.on_commit do
          @built.each { |record| @records << record unless @records.any? { |loaded| loaded.id == record.id } } if @loaded
          @built = [] of Target
        end
        true
      end

      # Whether *held*, waiting in the queue, is *record* itself: a class record only, since a struct is a copy.
      private def queued_same?(held : Target, record : Target) : Bool
        {% if Target < Reference %}
          held.same?(record)
        {% else %}
          false
        {% end %}
      end

      # A join row from the owner to the saved *record*, unless there is one.
      private def link_record(record : Target) : Nil
        target_id = target_record_id(record)
        safe_db_operation do
          Through.on(binding).find_or_create_by({@key => bound_id(owner_id), @target_key => bound_id(target_id)})
        end
      end

      def exists?(**attributes) : Bool
        return false if @id.nil?
        return !empty? if attributes.empty?
        safe_db_operation { target_matches(attributes).exists? }
      end

      # Check if the collection includes a specific record
      def includes?(record : Target) : Bool
        return false if @id.nil?
        record = record.with_binding(binding)
        if @loaded
          @records.any? { |local_record| local_record.id == record.id }
        else
          record_id = target_record_id(record)
          safe_db_operation do
            result = CQL::Query
              .new(Through.on(binding).schema)
              .from(@through_table)
              .where({@key => bound_id(owner_id), @target_key => bound_id(record_id)})
              .limit(1)
              .first(Through)
            !result.nil?
          rescue DB::NoResultsError
            false
          end
        end
      end

      # Set the associated record IDs (replaces current associations). The old links are removed and
      # the new ones written in one transaction, each id once.
      def ids=(ids : Array)
        join_schema = Through.on(binding).schema
        join_schema.transaction do
          join_schema.on_rollback { @loaded = false }
          clear_join_records
          link(ids)
        end

        # Reload if already loaded
        reload if @loaded
      end

      # One INSERT per chunk of ids; a row binds two values.
      private def link(ids : Array) : Nil
        chunk_size = Through.on(binding).adapter.dialect.max_bind_params // 2
        CQL::ActiveRecord::IdChunks.each(ids, chunk_size) do |chunk|
          values = chunk.map { |id| {@key => bound_id(owner_id), @target_key => id} }
          safe_db_operation do
            CQL::Insert.new(Through.on(binding).schema).into(@through_table).values(values).commit
          end
        end
      end

      # Get associated record IDs
      def ids
        return @records.compact_map(&.id) if @id.nil? # a new owner: none, typed as the loaded ids
        if @loaded
          @records.compact_map(&.id)
        else
          safe_db_operation do
            through_records = CQL::Query
              .new(Through.on(binding).schema)
              .from(@through_table)
              .where({@key => bound_id(owner_id)})
              .all(Through)

            through_records.compact_map { |record| Target.id_from(record.attributes[@target_key]?) }
          end
        end
      end

      # Add multiple records to the association
      def concat(records : Array(Target)) : Array(Target)
        records.each { |record| self << record }
        @loaded ? @records : all
      end

      # Remove multiple records from the association
      def remove(records : Array(Target)) : Array(Target)
        records.each { |record| delete(record) }
        @loaded ? @records : all
      end

      # Override find to properly handle many-to-many relationships via join table
      # - **param** : attributes (NamedTuple | Hash(Symbol, DB::Any))
      # - **return** : Array(Target)
      def find(**attributes)
        return [] of Target if @id.nil?
        safe_db_operation { target_matches(attributes).all }
      end

      # Override find_by to properly handle many-to-many relationships via join table
      # - **param** : attributes (NamedTuple | Hash(Symbol, DB::Any))
      # - **return** : Target?
      def find_by(**attributes)
        return if @id.nil?
        safe_db_operation { target_matches(attributes).first }
      end

      # The associated targets with *attributes* in one statement:
      # `WHERE <attributes> AND id IN (SELECT <target_key> FROM <through> WHERE <key> = ?)`.
      # Going through `Target.on(binding).where` keeps the target's default scope (soft deletes) and returns
      # each target once.
      private def target_matches(attributes : A) : CQL::ActiveRecord::Queryable::QueryBuilder(Target) forall A
        # Decided at compile time: `where` with no arguments is `where.not`'s chain, not a relation.
        targets = {% if A.keys.empty? %} Target.on(binding).query {% else %} Target.on(binding).where(**attributes) {% end %}
        condition = associated_targets
        targets.where { condition }
      end

      # `<target pk> IN (SELECT <target_key> FROM <through> WHERE <key> = ?)`: the parent's targets.
      private def associated_targets
        associated_ids = CQL::Query.new(Through.on(binding).schema).from(@through_table).select(@target_key).where({@key => bound_id(owner_id)})
        Target.table_column(Target.primary_key_column).in(associated_ids)
      end
    end
  end
end
