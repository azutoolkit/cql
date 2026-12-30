require "./base_relation"

module CQL::ActiveRecord::Relations
  # Logger for deprecation warnings
  Log = ::Log.for("CQL::Relations")

  # Collection for one-to-many relationships.
  #
  # This class manages the relationship between two tables through a foreign key
  # column in the target table and provides methods to manage the association
  # between the two tables and query records in the associated table based on
  # the foreign key value of the parent record.
  # - **param** : Target (CQL::ActiveRecord::Model) - The target model
  # - **param** : Pk - The parent's primary key type
  #
  # `has_many` returns one, for example `has_many :posts, Post, foreign_key: :user_id` in `User`:
  #
  # ```
  # user.posts.create(title: "Hello World")
  # user.posts.size # => 1
  # ```
  class Collection(Target, Pk)
    include Enumerable(Target)
    include BaseRelation

    getter binding : CQL::Binding?
    @base_query : CQL::Query?
    @records : Array(Target) = [] of Target
    @target_table : Symbol
    @loaded : Bool = false
    @dependent : Symbol = :nullify
    # Records `build` made, kept for the owner's save to save (`autosave: true` only)
    @built : Array(Target) = [] of Target
    # Loaded records nested attributes marked with `_destroy`, deleted by the owner's save
    @destroying : Array(Target) = [] of Target
    @strict_reads : {String, String}? = nil

    # Initialize the collection class for a one-to-many relationship
    # - **param** : key (Symbol) - The foreign key in the target table (e.g., :user_id)
    # - **param** : id (Pk) - The id value for the parent record
    # - **param** : cascade (Bool) - Whether to delete associated records when parent is deleted (deprecated, use dependent)
    # - **param** : query (CQL::Query) - Base query; the collection scopes it to the parent and operations run on clones of it
    # - **param** : auto_load (Bool) - Whether to automatically load associated records
    # - **param** : dependent (Symbol) - Dependency handling strategy
    # - **param** : polymorphic ({Symbol, String}) - For `has_many ..., as:`, the target's type column and the value
    #   naming the parent's model in it: the collection reads, writes and clears both columns
    # - **param** : inverse (Proc(Target, Target)) - Sets the owner on each record the collection loads or builds (the
    #   inverse association), returning the record
    # - **param** : autosave (Bool) - Keep what `build` makes in `built`, for the owner's save to save. With it, *id* may
    #   be nil (an owner not saved yet): the collection is then empty and only builds; what needs the owner's id raises
    #   `UnsavedRecord`
    # - **return** : Collection(Target, Pk)
    #
    # **Example**
    #
    # ```
    # CQL::ActiveRecord::Relations::Collection(Post, Int64).new(
    #   :user_id,
    #   1_i64,
    #   query: CQL::Query.new(Post.schema).from(Post.table),
    #   dependent: :destroy
    # )
    # ```
    def initialize(
      @key : Symbol,                         # foreign key (e.g., user_id)
      @id : Pk?,                             # parent id value; nil for an owner not saved yet (autosave)
      @cascade : Bool = false,               # delete associated records (deprecated)
      query @base_query : CQL::Query? = nil, # base query, scoped to the parent; the target model's own by default
      auto_load : Bool = false,              # automatically load records
      @dependent : Symbol = :nullify,        # dependency strategy
      @binding : CQL::Binding? = nil,
      @polymorphic : {Symbol, String}? = nil, # the type column and this owner's name in it (`has_many ..., as:`)
      @inverse : Proc(Target, Target)? = nil, # gives a loaded or built record its association back to the owner
      @autosave : Bool = false,               # keep built records for the owner's save
    )
      @binding ||= @base_query.try(&.schema.binding)
      @target_table = Target.table
      @records = [] of Target

      # Handle legacy cascade parameter with deprecation warning
      if @cascade
        Log.warn { "DEPRECATION WARNING: The 'cascade' parameter is deprecated and will be removed in v1.0.0. Use 'dependent: :destroy' instead." }
        @dependent = :destroy if @dependent == :nullify
      end

      reload if auto_load
    end

    # Implements the each method for the Enumerable module
    # - **param** : block (Block(Target))
    # - **return** : Nil
    def each(&block : Target ->)
      load_records unless @loaded
      @records.each(&block)
    end

    # Returns all associated records
    # - **return** : Array(Target)
    #
    # **Example**
    #
    # ```
    # user.posts.all
    # ```
    def all : Array(Target)
      load_records unless @loaded
      @records
    end

    # Execute a query and return results of specified type
    # This is used for method chaining with where, limit, offset, etc.
    # - **param** : type (Class) - The model type to return
    # - **return** : Array(T)
    #
    # **Example**
    #
    # ```
    # user.posts.offset(2).all(Post)
    # ```
    def all(type : T.class) : Array(T) forall T
      # This method should not be called on the collection directly
      # It's only available after chaining query methods
      load_records unless @loaded
      @records.as(Array(T))
    end

    # Reloads the association records from the database
    # - **return** : Array(Target)
    #
    # **Example**
    #
    # ```
    # user.posts.reload
    # ```
    def reload
      # An owner not saved yet has none
      @records = @id.nil? ? [] of Target : safe_db_operation do
        query.all.map { |record| with_inverse(record) }
      end
      @loaded = true
      @records
    end

    # Check if the collection has been loaded
    # - **return** : Bool
    def loaded? : Bool
      @loaded
    end

    # Loads records if they haven't been loaded yet
    # - **return** : Array(Target)
    private def load_records
      return if @loaded
      # An owner not saved yet reads nothing, so it has nothing to refuse
      @strict_reads.try { |model, association| CQL::ActiveRecord::StrictLoading.violation(model, association) } unless @id.nil?
      reload
    end

    # :nodoc:
    # The owner's model and this association's name while the owner is strict loading (its lazy read is refused),
    # else nil. The owner's getter sets it each time it hands the collection out.
    def _strict_reads=(@strict_reads : {String, String}?) : {String, String}?
    end

    # Inject preloaded records without database query
    # Used by eager loading/preload to set association data that was
    # loaded in a batch query to avoid N+1 queries.
    # - **param** : records (Array(Target)) - The preloaded records
    # - **return** : Nil
    def _inject_preloaded(records : Array(Target)) : Nil
      @records = records.map { |record| with_inverse(record) }
      @loaded = true
    end

    # Returns a list of primary keys for the associated records
    # - **return** : Array(Pk)
    #
    # **Example**
    #
    # ```
    # user.posts.ids
    # ```
    def ids
      load_records unless @loaded
      @records.compact_map(&.id)
    end

    # Adds a record to the collection, as `create(record)` does.
    # - **param** : record (Target)
    # - **return** : Array(Target)
    # - **raise** : CQL::RecordInvalid when a saved record fails its validations
    #
    # **Example**
    #
    # ```
    # user.posts << Post.new(title: "Hello World")
    # ```
    def <<(record : Target)
      record = record.with_binding(binding)
      load_records unless @loaded
      list_written(create(record))
      @records
    end

    # Checks if the collection is empty
    # - **return** : Bool
    #
    # **Example**
    # ```
    # user.posts.empty?
    # ```
    def empty?
      return @records.empty? if @loaded
      return true if @id.nil?

      safe_db_operation { !query.exists? }
    end

    # Checks if any records exist with the given attributes
    # - **param** : attributes (NamedTuple)
    # - **return** : Bool
    def exists?(**attributes)
      return !empty? if attributes.empty?
      return false if @id.nil?

      safe_db_operation { query.exists?(**attributes) }
    end

    # Returns the first record in the collection
    # - **return** : Target?
    def first?
      load_records unless @loaded
      @records.first?
    end

    # Returns the first record in the collection, raises if none found
    # - **return** : Target
    # - **raise** : AssociationNotFound if no records exist
    def first
      result = first?
      raise AssociationNotFound.new("No records found in collection") if result.nil?
      result
    end

    # Returns the last record in the collection
    # - **return** : Target?
    def last?
      load_records unless @loaded
      @records.last?
    end

    # Returns the last record in the collection, raises if none found
    # - **return** : Target
    # - **raise** : AssociationNotFound if no records exist
    def last
      result = last?
      raise AssociationNotFound.new("No records found in collection") if result.nil?
      result
    end

    # Returns the number of associated records
    # - **return** : Int32
    #
    # **Example**
    #
    # ```
    # user.posts.size
    # ```
    def size
      load_records unless @loaded
      @records.size
    end

    # Count records directly from database without loading
    # - **return** : Int64
    def count : Int64
      return @records.size.to_i64 if @loaded
      return 0_i64 if @id.nil?

      safe_db_operation do
        query.count.to_i64
      end
    end

    # Find associated records matching the given attributes
    # - **param** : attributes (NamedTuple | Hash(Symbol, DB::Any))
    # - **return** : Array(Target)
    #
    # **Example**
    #
    # ```
    # user.posts.find(title: "Hello World")
    # ```
    def find(**attributes)
      CQL::ActiveRecord::ColumnCheck.keys!(Target, attributes)
      return [] of Target if @id.nil?
      safe_db_operation do
        matching(attributes).all.map { |record| with_inverse(record) }
      end
    end

    # Finds a single record by attributes
    # - **param** : attributes (NamedTuple | Hash(Symbol, DB::Any))
    # - **return** : Target?
    def find_by(**attributes)
      CQL::ActiveRecord::ColumnCheck.keys!(Target, attributes)
      return if @id.nil?
      safe_db_operation do
        matching(attributes).first.try { |record| with_inverse(record) }
      rescue DB::NoResultsError
        nil
      end
    end

    # Creates a new, unsaved record with the parent association set
    # - **param** : attributes (NamedTuple | Hash(Symbol, DB::Any))
    # - **return** : Target
    #
    # **Example**
    #
    # ```
    # post = user.posts.build(title: "New Post")
    # post.save! # => true
    # ```
    def build(**attributes)
      record = new_target(attributes)
      @built << record if @autosave
      record
    end

    # The records `build` made that the owner's next save saves (`has_many ..., autosave: true`), in the order they
    # were built; empty without autosave. Once that save commits they are among the loaded records, if the collection
    # was loaded, and no longer here. A struct record here is a copy of the one `build` returned: what is set on that
    # one after `build` is not saved. A copy of the list.
    def built : Array(Target)
      @built.dup
    end

    # :nodoc:
    # `accepts_nested_attributes_for`: each row without an `:id` builds a record (unless *reject_if* answers true, or
    # *allow_destroy* and a true `:_destroy`), each row with one changes the loaded record of that id, or marks it for
    # deletion when *allow_destroy* and its `:_destroy` is true. Nothing is written: the owner's next save does it.
    # Every id is checked before any row is applied (`CQL::RecordNotFound` for an id that is not one of the owner's
    # records, `ArgumentError` for more than *limit* rows or an id in two rows), and a row that raises puts the
    # collection back as it was.
    def _assign_nested(rows : Array(Hash(Symbol, DB::Any)), allow_destroy : Bool, limit : Int32?, reject_if : Proc(Hash(Symbol, DB::Any), Bool)?) : Nil
      if limit && rows.size > limit
        raise ArgumentError.new("#{Target.name}: at most #{limit} nested records may be given, got #{rows.size}")
      end
      keyed = rows.select { |row| nested_key(row) }
      all unless keyed.empty?
      keys = keyed.compact_map { |row| nested_key(row) }
      raise ArgumentError.new("#{Target.name}: a nested id may be given in one row only") unless keys.uniq.size == keys.size
      keys.each do |key|
        next if @records.any? { |loaded| loaded.id.to_s == key }
        raise CQL::RecordNotFound.new("#{Target.name}: a nested row names an id that is not among the records of this association")
      end
      before = {@built.dup, @records.dup, @destroying.dup}
      begin
        rows.each { |row| assign_nested_row(row, allow_destroy, reject_if) }
      rescue ex
        @built, @records, @destroying = before
        raise ex
      end
    end

    private def assign_nested_row(row : Hash(Symbol, DB::Any), allow_destroy : Bool, reject_if : Proc(Hash(Symbol, DB::Any), Bool)?) : Nil
      destroy = allow_destroy && CQL::ActiveRecord::Relations::NestedAttributes.truthy?(row[:_destroy]?)
      fields = row.reject(:id, :_destroy)
      unless key = nested_key(row)
        @built << with_inverse(with_owner(Target.from_hash(fields).with_binding(binding))) unless destroy || reject_if.try(&.call(fields))
        return
      end
      index = @records.index! { |loaded| loaded.id.to_s == key }
      if destroy
        @destroying << @records.delete_at(index)
      else
        record = @records[index]
        record.attributes(fields)
        @records[index] = record
      end
    end

    # A row's `:id` as text, nil when it has none (or a blank one)
    private def nested_key(row : Hash(Symbol, DB::Any)) : String?
      key = row[:id]?.to_s.strip
      key.empty? ? nil : key
    end

    # The loaded records that `accepts_nested_attributes_for` marked with `_destroy`, deleted by the owner's next save.
    def marked_for_destruction : Array(Target)
      @destroying.dup
    end

    # :nodoc:
    # Drops the loaded records, read again on next access; the records built stay built.
    def _forget_loaded : Nil
      @loaded = false
      @records = [] of Target
    end

    # :nodoc:
    # Points a collection made for a new owner at the owner's id, once the owner has one without the save that would
    # have done it (`create!` runs no callbacks). The records still built stay built.
    def _adopt(owner_id : Pk?) : self
      if @id.nil? && owner_id
        @id = owner_id
        @loaded = false
      end
      self
    end

    # :nodoc:
    # The owner's save: points the collection at *owner_id*, deletes the records nested attributes marked (`delete!`,
    # with callbacks and `dependent:`), then yields each built record and each loaded one with the owner's key set; the
    # block saves it if it must and answers whether that worked and the record. Stops at the first that did not. When
    # *schema*'s transaction commits, the built records join the loaded ones; when it rolls back, the collection is
    # put back as it was.
    def _autosave(schema : CQL::Schema, saved_id : Pk, & : Target -> {Bool, Target}) : Bool
      return true if @id == saved_id && @built.empty? && @records.empty? && @destroying.empty?
      before = {@id, @built.dup, @records.dup, @destroying.dup}
      schema.on_rollback { @id, @built, @records, @destroying = before }
      @id = saved_id
      # Deletes first, so a replaced row frees its unique values; a deleted record leaves the queue at once
      while marked = @destroying.first?
        deleted = begin
          marked.delete!
        rescue ex : BaseRelation::RelationError
          raise NestedAttributes::DeleteRefused.new(ex.message)
        end
        return false unless deleted
        @destroying.shift
      end
      {@built, @records}.each do |records|
        records.each_with_index do |record, index|
          saved, records[index] = yield with_inverse(with_owner(record))
          return false unless saved
        end
      end
      list_built_on_commit(schema)
      true
    end

    # Creates a new record with the given attributes and saves it
    # - **param** : attributes (NamedTuple | Hash(Symbol, DB::Any))
    # - **return** : Target
    # - **raise** : RelationError
    #
    # **Example**
    #
    # ```
    # user.posts.create(title: "Hello World")
    # ```
    def create(**attributes)
      record = new_target(attributes, saved_owner: true)
      safe_db_operation do
        record.create!
        list_written(record)
        record
      end
    end

    # Associates *record* with the parent: a new record is inserted without validations, a saved
    # one (soft-deleted included) gets its foreign key updated with `save!`.
    # - **param** : record (Target)
    # - **return** : Target
    # - **raise** : RelationError, or CQL::RecordInvalid when a saved record fails its validations
    def create(record : Target)
      record = with_inverse(with_owner(record.with_binding(binding), saved_owner: true))
      safe_db_operation do
        if record.new_record?
          record = with_inverse(Target.on(binding).create!(record))
        else
          record.save!
        end
        record
      end
    end

    # Delete the associated record from the parent record if it exists
    # - **param** : record (Target)
    # - **return** : Bool
    #
    # **Example**
    #
    # ```
    # post = user.posts.create(title: "Hello World")
    # user.posts.delete(post) # => true
    # ```
    def delete(record : Target)
      record.check_writable!("delete")
      record = record.with_binding(binding)
      delete(target_record_id(record))
    end

    # Delete the associated record from the parent record if it exists
    # - **param** : id (Pk)
    # - **return** : Bool
    #
    # **Example**
    #
    # ```
    # post = user.posts.create(title: "Hello World")
    # user.posts.delete(post.id!) # => true
    # ```
    def delete(id : Int | String | UUID)
      result = safe_db_operation do
        delete_where(owner_values.merge({Target.primary_key_column => bound_id(id)})) > 0
      end

      if result && @loaded
        @records.reject! { |record| record.id == id }
      end

      result
    end

    # Delete all associated records
    # - **return** : Int64 - Number of records deleted
    def delete_all : Int64
      result = safe_db_operation { delete_where(owner_values) }

      if @loaded
        @records.clear
      end

      result
    end

    # Set all foreign keys to nil (nullify association)
    # - **return** : Int64 - Number of records updated
    def nullify_all : Int64
      result = safe_db_operation do
        Target.cql_sti_scoped(CQL::Update.new(Target.on(binding).schema).table(Target.table))
          .set(cleared_values)
          .where(owner_values)
          .commit
          .rows_affected
      end

      if @loaded
        @records.each(&.attributes(cleared_values))
        @records.clear # Clear the collection since records are no longer associated
      end

      result
    end

    # Associates the parent record with the records that match the primary keys provided
    # - **param** : ids (Array(Pk))
    # - **return** : Array(Target)
    #
    # **Example**
    #
    # ```
    # user.posts.ids = [1_i64, 2_i64, 3_i64]
    # ```
    def ids=(ids : Array)
      safe_db_operation do
        target_key = Expression::Column.new(Target.cql_column(Target.primary_key_column))
        CQL::ActiveRecord::IdChunks.each(ids, Target.adapter.dialect.max_bind_params - 1) do |chunk|
          Target.cql_sti_scoped(CQL::Update.new(Target.on(binding).schema).table(Target.table)).set(owner_values).where { target_key.in(chunk) }.commit
        end
        reload
      end
    end

    # The association as a relation: a `QueryBuilder(Target)` scoped to the parent record, so every query method
    # (typed blocks, `order_by`, `joins`, `pluck`, scopes ...) works on it. It starts from the target model's query, so
    # its `default_scope` and soft-delete filter apply, as they do to `preload`.
    #
    # ```
    # user.posts.query.where { published == true }.order_by(id: :desc).limit(5).all
    # ```
    def query : CQL::ActiveRecord::Queryable::QueryBuilder(Target)
      scoped_to_parent(target_model.query)
    end

    # The association's rows matching *conditions*, as a relation:
    # `user.posts.where(title: "Hello").where(published: true).all`.
    def where(**conditions)
      query.where(**conditions)
    end

    # A raw SQL fragment with bound `?` / `:name` values, scoped to this association.
    def where(__sql sql : String, *positional, **named)
      query.where(sql, *positional, **named)
    end

    # Typed conditions on the target's columns: `user.posts.where { published == true }`.
    def where(&)
      query.where { |columns| with columns yield columns }
    end

    # At most *limit_count* of the association's rows, as a relation.
    def limit(limit_count : Int32)
      query.limit(limit_count)
    end

    # The association's rows after the first *offset_count*, as a relation.
    def offset(offset_count : Int32)
      query.offset(offset_count)
    end

    # The association's rows in this order, as a relation: `user.posts.order(created_at: :desc)`.
    def order(**order_by)
      query.order(**order_by)
    end

    # Sets *attrs* on the association's rows, with no validations or callbacks; returns how many changed.
    def update_all(**attrs) : Int64
      query.update_all(**attrs)
    end

    # Order by typed columns; an unknown column does not compile: `user.posts.order_by(created_at: :desc)`.
    def order_by(**fields)
      query.order_by(**fields)
    end

    # Clears all associated records from the parent record with the association's `dependent:`
    # strategy (`:destroy`, `:delete_all`, or `:nullify`, the default, which needs a nullable foreign key)
    # - **return** : Int64 - Number of records affected
    #
    # **Example**
    # ```
    # user.posts.create(title: "Hello World")
    # user.posts.clear
    # ```
    def clear
      records_affected = 0_i64

      case @dependent
      when :destroy
        # Call destroy on each record (triggers callbacks)
        records = _every_record
        all_or_none do
          records.each do |record|
            record = record.with_binding(binding)
            safe_db_operation { record.delete! }
            records_affected += 1
          end
        end
      when :delete_all
        # One statement, without callbacks (a soft-deletable target is soft deleted, with its callbacks)
        records_affected = delete_all
      when :nullify
        # Set foreign keys to nil
        records_affected = nullify_all
      else
        # Default to nullify for backward compatibility
        records_affected = nullify_all
      end

      reload if @loaded
      records_affected
    end

    # :nodoc:
    # The parent's records whatever the target's `default_scope` or soft-delete filter: those a delete covers. A
    # record already loaded is given as the collection holds it.
    def _every_record : Array(Target)
      return [] of Target if @id.nil?
      held = (@loaded ? @records : [] of Target).index_by(&.id)
      safe_db_operation { every_row.all.map { |record| held[record.id]? || with_inverse(record) } }
    end

    # :nodoc:
    # Whether the parent has any record, hidden ones included.
    def _any_row? : Bool
      !@id.nil? && safe_db_operation { every_row.exists? }
    end

    # Runs a destroy in one transaction on the target's schema (a savepoint inside an open one), so a target whose
    # `delete!` raises (a stale one) rolls back the deletes before it, and a rollback has the collection load its rows
    # again. Statements on another schema, such as a many_to_many join table's, run outside it.
    private def all_or_none(&)
      Target.on(binding).schema.transaction do
        Target.on(binding).schema.on_rollback { @loaded = false }
        yield
      end
    end

    # Check if the collection includes a specific record
    # - **param** : record (Target)
    # - **return** : Bool
    def includes?(record : Target) : Bool
      record = record.with_binding(binding)
      load_records unless @loaded
      @records.any? { |local_record| local_record.id == record.id }
    end

    # Explicitly implement Enumerable methods that use blocks to avoid forwarding issues

    # Map over the collection
    # - **param** : block (Block(Target, U))
    # - **return** : Array(U)
    def map(&block : Target -> U) forall U
      load_records unless @loaded
      @records.map(&block)
    end

    # Select records matching the given block
    # - **param** : block (Block(Target, Bool))
    # - **return** : Array(Target)
    def select(&block : Target -> Bool)
      load_records unless @loaded
      @records.select(&block)
    end

    # Reject records matching the given block
    # - **param** : block (Block(Target, Bool))
    # - **return** : Array(Target)
    def reject(&block : Target -> Bool)
      load_records unless @loaded
      @records.reject(&block)
    end

    # Find the first record matching the given block
    # - **param** : block (Block(Target, Bool))
    # - **return** : Target?
    def find(&block : Target -> Bool)
      load_records unless @loaded
      @records.find(&block)
    end

    # Check if any record matches the given block
    # - **param** : block (Block(Target, Bool))
    # - **return** : Bool
    def any?(&block : Target -> Bool)
      load_records unless @loaded
      @records.any?(&block)
    end

    # Check if all records match the given block
    # - **param** : block (Block(Target, Bool))
    # - **return** : Bool
    def all?(&block : Target -> Bool)
      load_records unless @loaded
      @records.all?(&block)
    end

    # Get element at index, returns nil if out of bounds
    # - **param** : index (Int32)
    # - **return** : Target?
    def []?(index : Int32)
      load_records unless @loaded
      @records[index]?
    end

    # Get element at index, raises if out of bounds
    # - **param** : index (Int32)
    # - **return** : Target
    def [](index : Int32)
      load_records unless @loaded
      @records[index]
    end

    # Convert to array
    # - **return** : Array(Target)
    def to_a
      load_records unless @loaded
      @records.dup
    end

    # Each with index
    # - **param** : block (Block(Target, Int32))
    # - **return** : Nil
    def each_with_index(&block : Target, Int32 ->)
      load_records unless @loaded
      @records.each_with_index(&block)
    end

    # Map with index
    # - **param** : block (Block(Target, Int32, U))
    # - **return** : Array(U)
    def map_with_index(&block : Target, Int32 -> U) forall U
      load_records unless @loaded
      @records.map_with_index(&block)
    end

    # Get the length/size of the collection
    # - **return** : Int32
    def length
      size
    end

    # Add multiple records to the collection
    # - **param** : records (Array(Target))
    # - **return** : Array(Target)
    def concat(records : Array(Target)) : Array(Target)
      load_records unless @loaded

      records.each do |record|
        record = record.with_binding(binding)
        next if includes?(record)
        record = with_inverse(with_owner(record, saved_owner: true))
        safe_db_operation { record.save! }
        list_written(record)
      end

      @records
    end

    # Remove records from the collection without deleting them
    # - **param** : records (Array(Target))
    # - **return** : Array(Target)
    def remove(records : Array(Target)) : Array(Target)
      load_records unless @loaded

      records.each do |record|
        record = record.with_binding(binding)
        if includes?(record) || linked?(record)
          record.attributes(cleared_values)
          safe_db_operation { record.save! }
          @records.reject! { |local_record| local_record.id == record.id }
        end
      end

      @records
    end

    # Adds *record*, just written, to the loaded records, unless it is there or a reload would hide it.
    private def list_written(record : Target) : Nil
      @records << record if @loaded && !includes?(record) && shown?(record)
    end

    # Once *schema*'s transaction commits, the records built, saved in it, join the loaded ones as `list_written` adds
    # them, and wait no longer; one built since waits on.
    private def list_built_on_commit(schema : CQL::Schema) : Nil
      saved = @built.map { |record| {record, record.id} }
      shown = @loaded ? @built.select { |record| shown?(record) } : [] of Target
      schema.on_commit do
        shown.each { |record| @records << record unless @records.any? { |loaded| loaded.id == record.id } } if @loaded
        @built = @built.reject do |record|
          saved.any? { |held, id| queued_same?(held, record) || (id && id == record.id) }
        end
      end
    end

    # Whether *held*, waiting in the queue, is *record* itself: a class record only, since a struct is a copy.
    private def queued_same?(held : Target, record : Target) : Bool
      {% if Target < Reference %}
        held.same?(record)
      {% else %}
        false
      {% end %}
    end

    # Whether a load returns *record*, a row of the parent: not a soft-deleted one, nor one the target's `default_scope`
    # hides. Only a target that has one, or a query of its own, is asked.
    private def shown?(record : Target) : Bool
      return false unless (id = record.id) && record.persisted?
      return true if @base_query.nil? && Target.static_query?
      safe_db_operation { query.where_primary_key(id).exists? }
    end

    # Whether *record*'s row is the parent's, also when the collection did not load it (a hidden one, say).
    private def linked?(record : Target) : Bool
      id = record.id
      return false if id.nil? || @id.nil?
      safe_db_operation { every_row.where_primary_key(id).exists? }
    end

    # Deletes the target rows matching *conditions* with one statement. Soft-deletable targets and targets that keep
    # a counter cache or touch their parent go through their query instead, which sets `deleted_at` or runs their
    # destroy callbacks.
    private def delete_where(conditions : Hash(Symbol, DB::Any)) : Int64
      if Target.responds_to?(:acts_as_paranoid?) || Target.cql_writes_parents?
        CQL::ActiveRecord::DefaultScope.skip { Target.on(binding).query }.where(conditions).delete_all
      else
        Target.cql_sti_scoped(CQL::Delete.new(Target.on(binding).schema).from(Target.table)).where(conditions).commit.rows_affected
      end
    end

    # Adds the condition that a row is the parent's to *query*.
    protected def scope_to_parent(query : CQL::Query) : CQL::Query
      query.where(owner_values)
    end

    # The owner's id; `UnsavedRecord` while the owner is not saved.
    protected def owner_id : Pk
      @id || raise UnsavedRecord.new("The owner of this #{Target} collection is not saved: only build is available until it is")
    end

    # The columns that name the parent: the foreign key, and the type column of a polymorphic association.
    private def owner_values : Hash(Symbol, DB::Any)
      values = {@key => bound_id(owner_id)} of Symbol => DB::Any
      @polymorphic.try { |(column, name)| values[column] = name }
      values
    end

    # A new target built from *attributes*, pointed at the parent and with its inverse set.
    private def new_target(attributes : NamedTuple, saved_owner : Bool = false) : Target
      safe_db_operation do
        with_inverse(with_owner(Target.new(**attributes).with_binding(binding), saved_owner))
      end
    end

    # *record* pointed at the parent: its foreign key, and its type column for a polymorphic association. Returned,
    # since a struct record is passed as a copy. *saved_owner*: the record is written now, so the owner must have an
    # id (`UnsavedRecord` otherwise).
    private def with_owner(record : Target, saved_owner : Bool = false) : Target
      owner_id if saved_owner
      record.attributes({@key => @id})
      if polymorphic = @polymorphic
        record.attributes({polymorphic[0] => polymorphic[1].as(DB::Any)})
      end
      record
    end

    # *record* with its association back to the owner set, when the association has an inverse.
    private def with_inverse(record : Target) : Target
      (inverse = @inverse) ? inverse.call(record) : record
    end

    # The same columns, emptied: what `nullify_all` and `remove` write.
    private def cleared_values : Hash(Symbol, DB::Any)
      owner_values.transform_values { nil.as(DB::Any) }
    end

    # The association's rows with *attributes*; all of them for none (`where` without arguments starts a chain).
    private def matching(attributes : A) : CQL::ActiveRecord::Queryable::QueryBuilder(Target) forall A
      {% if A.keys.empty? %} query {% else %} query.where(**attributes) {% end %}
    end

    # The parent's rows of *relation*, or of the base query the collection was made with.
    private def scoped_to_parent(relation : CQL::ActiveRecord::Queryable::QueryBuilder(Target)) : CQL::ActiveRecord::Queryable::QueryBuilder(Target)
      if base = @base_query
        relation = CQL::ActiveRecord::Queryable::QueryBuilder(Target).new(base, Target)
      end
      relation.with_query { |query| scope_to_parent(query) }
    end

    # The parent's rows without the target's `default_scope` and soft-delete filter (a base query is read as given).
    private def every_row : CQL::ActiveRecord::Queryable::QueryBuilder(Target)
      scoped_to_parent(target_model.unscoped)
    end

    private def target_model : CQL::ActiveRecord::BoundModel(Target)
      Target.on(binding)
    end

    # *id* as a bound value (UUIDs as strings)
    private def bound_id(id) : DB::Any
      CQL::ActiveRecord::IdChunks.bound(id)
    end
  end
end
