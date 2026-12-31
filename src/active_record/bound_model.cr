require "yaml"
require "./row_condition"

module CQL::ActiveRecord
  # An explicit model receiver. Query methods execute on its binding; arbitrary
  # application class methods are intentionally not delegated.
  class BoundModel(T)
    getter binding : CQL::Binding?

    def initialize(@binding : CQL::Binding? = nil)
    end

    def schema : CQL::Schema
      @binding.try(&.schema(T.schema)) || T.schema
    end

    def table
      T.table
    end

    private def declared_table : CQL::Table
      schema.fetch_table(table, model: T.name)
    end

    def primary_key_column
      T.primary_key_column
    end

    def adapter
      schema.adapter
    end

    @strict_loading : Bool? = nil

    def query
      original = T.query
      with_strict_loading(@binding ? original.rebind(schema) : original)
    end

    # This handle with its queries `strict_loading(value)` (see `QueryBuilder#strict_loading`); nil leaves them as
    # the model says.
    def strict_loading(value : Bool? = true) : BoundModel(T)
      BoundModel(T).new(@binding).tap(&.strict_loading = value)
    end

    protected setter strict_loading : Bool?

    private def with_strict_loading(relation)
      strict = @strict_loading
      strict.nil? ? relation : relation.strict_loading(strict)
    end

    def with_deleted
      with_strict_loading(T.with_deleted.rebind(schema))
    end

    def unscoped
      with_strict_loading(T.unscoped.rebind(schema))
    end

    def only_deleted
      with_strict_loading(T.only_deleted.rebind(schema))
    end

    def where
      query.where
    end

    def where(&)
      columns = T.cql_columns
      condition = with columns yield columns
      query.where { condition }
    end

    # Typed `pluck { {id, name} }` through this handle.
    def pluck(&)
      query.pluck { |columns| with columns yield columns }
    end

    # Typed `pluck_async { {id, name} }` through this handle.
    def pluck_async(&)
      query.pluck_async { |columns| with columns yield columns }
    end

    # Typed `pick { {id, name} }` through this handle.
    def pick(&)
      query.pick { |columns| with columns yield columns }
    end

    def having(&)
      columns = T.cql_columns
      condition = with columns yield columns
      query.having { condition }
    end

    # Typed join conditions keep their column scope only through a forward of their own: `method_missing`
    # passes a block on with a plain `yield`.
    #
    # Association names reach a bound model as Symbols: Crystal tries `method_missing` before it would take a
    # literal as the model's `Association`, so these forwards take the names as they come and the relation checks
    # them when the call runs. `Model.joins(:posts)` and relations check them when the program compiles. A member
    # of the model's `Association` is typed `Enum` here: Crystal finds no `T::Association` through a model that
    # has subclasses, and `cql_association_name` still refuses another model's member when the program compiles.
    def joins(association : Enum | String | Symbol, &)
      query.joins(association_text(association)) { |columns| with columns yield columns }
    end

    # :ditto:
    def left_joins(association : Enum | String | Symbol, &)
      query.left_joins(association_text(association)) { |columns| with columns yield columns }
    end

    # :ditto:
    def joins(association : Enum | String | Symbol, **nested)
      query.joins(association_text(association), **nested)
    end

    # :ditto:
    def joins(association : Enum | String | Symbol, *associations : Enum | String | Symbol, **nested)
      query.joins(association_text(association), *associations.map { |name| association_text(name) }, **nested)
    end

    # :ditto:
    def left_joins(association : Enum | String | Symbol, **nested)
      query.left_joins(association_text(association), **nested)
    end

    # :ditto:
    def left_joins(association : Enum | String | Symbol, *associations : Enum | String | Symbol, **nested)
      query.left_joins(association_text(association), *associations.map { |name| association_text(name) }, **nested)
    end

    # :ditto:
    def preload(**nested)
      query.preload(**nested)
    end

    # :ditto:
    def preload(association : Enum | String | Symbol, **nested)
      query.preload(association_text(association), **nested)
    end

    # :ditto:
    def preload(association : Enum | String | Symbol, *associations : Enum | String | Symbol, **nested)
      query.preload(association_text(association), *associations.map { |name| association_text(name) }, **nested)
    end

    # :ditto:
    def eager_load(association : Enum | String | Symbol)
      query.eager_load(association_text(association))
    end

    # :ditto:
    def eager_load(association : Enum | String | Symbol, *associations : Enum | String | Symbol)
      query.eager_load(association_text(association), *associations.map { |name| association_text(name) })
    end

    private def association_text(association : Enum) : String
      T.cql_association_name(association).to_s
    end

    private def association_text(association : String | Symbol) : String
      association.to_s
    end

    def find?(id)
      query.find(id)
    end

    def build(**fields) : T
      T.build(**fields).with_binding(@binding)
    end

    # As `build`, then yields the record (see `QueryBuilder#build`). A class model only.
    def build(**fields, & : T ->) : T
      CQL::ActiveRecord::BlockRecord.check!(T)
      record = build(**fields)
      yield record
      record
    end

    def create!(attributes : Hash(Symbol, DB::Any)) : T
      T.create!(attributes, self).with_binding(@binding)
    end

    def create!(**fields) : T
      ColumnCheck.keys!(T, fields, ColumnCheck::Inserted)
      create!(T.cql_bindings(fields))
    end

    def create!(record : T) : T
      T.create!(record.with_binding(@binding))
    end

    def find_or_create_by(fields : Hash(Symbol, DB::Any)) : T
      query.find_or_create_by(fields)
    end

    def find_or_create_by(**fields) : T
      query.find_or_create_by(**fields)
    end

    def insert
      CQL::Insert.new(schema).into(table)
    end

    def update
      T.cql_sti_scoped(CQL::Update.new(schema).table(table))
    end

    def delete
      T.cql_sti_scoped(CQL::Delete.new(schema).from(table))
    end

    def update_of(id)
      update.where(T.primary_key_conditions(id))
    end

    def delete_of(id)
      delete.where(T.primary_key_conditions(id))
    end

    def update_row!(id, & : CQL::Update -> CQL::Update)
      result = (yield update_of(id)).commit
      return result if result.rows_affected > 0
      rows = CQL::ActiveRecord::Queryable::QueryBuilder(T).from_model(T).rebind(schema).where_primary_key(id)
      rows = rows.with_query(&.lock) if schema.dialect.supports_row_locks?
      return result if rows.exists?
      raise CQL::RecordNotFound.new("#{T}: the UPDATE matched no row")
    end

    def update!(record : T)
      T.update!(record.with_binding(@binding))
    end

    def update_with_lock!(record : T)
      T.update_with_lock!(record.with_binding(@binding))
    end

    def update!(id, attributes : Hash(Symbol, DB::Any))
      T.update!(id, attributes, self)
    end

    def update!(id, **fields)
      ColumnCheck.keys!(T, fields, ColumnCheck::Unjoined)
      update!(id, T.cql_bindings(fields))
    end

    def update_by(where_attrs, update_attrs)
      attributes = update_attrs.dup
      attributes.delete(primary_key_column) unless T.composite_primary_key?
      update.set(attributes).where(where_attrs).commit
    end

    def update_all(attrs)
      update.set(attrs).commit
    end

    def delete!(id)
      {% if T.has_method?(:deleted?) %}
        record = unscoped.find(id)
        record ? record.delete! : false
      {% else %}
        delete_of(id).commit
      {% end %}
    end

    def force_delete!(id)
      delete_of(id).commit
    end

    def delete_by!(**fields)
      ColumnCheck.keys!(T, fields, ColumnCheck::Unjoined)
      {% if T.has_method?(:deleted?) %}
        affected = 0_i64
        schema.transaction do
          unscoped.where(**fields).all.each { |record| affected += 1 if record.delete! }
        end
        DB::ExecResult.new(rows_affected: affected, last_insert_id: 0_i64)
      {% else %}
        delete.where(**T.cql_normalized(fields)).commit
      {% end %}
    end

    def force_delete_by!(**fields)
      ColumnCheck.keys!(T, fields, ColumnCheck::Unjoined)
      delete.where(**T.cql_normalized(fields)).commit
    end

    def force_delete_all
      delete.commit
    end

    def restore!(id) : Bool
      record = unscoped.find(id)
      record && record.deleted? ? record.restore! : false
    end

    def restore_all : Int64
      total = 0_i64
      each_keys_condition(deleted_keys, 1) do |keys|
        total += update.set(deleted_at: nil).where { keys }.commit.rows_affected
      end
      total
    end

    # The keys of the soft-deleted rows: a composite key's tuples are read from the rows.
    private def deleted_keys : Array
      {% if T.has_method?(:_cql_composite_key) %}
        only_deleted.all.compact_map(&._cql_key)
      {% else %}
        only_deleted.ids(as: T.stored_id_type)
      {% end %}
    end

    def count_with_deleted(column : Symbol = :*)
      with_deleted.count(column)
    end

    def count_only_deleted(column : Symbol = :*)
      only_deleted.count(column)
    end

    # Deletes the rows with *ids* (soft-deletable models set `deleted_at`), only those that still meet *only* when it is
    # given; returns how many.
    def delete_ids(ids : Array, only : RowCondition? = nil) : Int64
      total = 0_i64
      each_keys_condition(ids, 1 + binds_of(only)) do |keys|
        {% if T.has_method?(:deleted?) %}
          total += narrowed(update.set(deleted_at: Time.utc).where(deleted_at: nil), only).where { keys }.commit.rows_affected
        {% else %}
          total += narrowed(delete, only).where { keys }.commit.rows_affected
        {% end %}
      end
      total
    end

    def delete_all
      query.delete_all
    end

    # Sets *attrs* on the rows with *ids*, one UPDATE per chunk of keys that fits the bind limit (each its own
    # statement: wrap the call in `transaction` for all or nothing); returns the rows changed. The columns are
    # checked first, so a wrong name raises even when no row is selected. Given *only*, a row that no longer meets it
    # is left alone.
    def update_ids(ids : Array, attrs : Hash(Symbol, DB::Any), only : RowCondition? = nil) : Int64
      check_update_columns(attrs, "update_all")
      return 0_i64 if ids.empty?
      total = 0_i64
      each_keys_condition(ids, attrs.size + binds_of(only)) do |keys|
        total += narrowed(update.set(attrs), only).where { keys }.commit.rows_affected
      end
      total
    end

    # Adds each amount to its counter column on the rows with *ids* (see `update_ids` for the chunks); returns the
    # rows changed. A table's version columns go up by one too, so a stale loaded record cannot be saved over the
    # new counts.
    def update_counter_ids(ids : Array, counters : Hash(Symbol, Int64), only : RowCondition? = nil) : Int64
      check_update_columns(counters.transform_values(&.as(DB::Any)), "update_counters")
      check_numeric_columns(counters.keys)
      counters = with_version_bump(counters)
      return 0_i64 if ids.empty?
      total = 0_i64
      each_keys_condition(ids, counters.size + binds_of(only)) do |keys|
        total += narrowed(update.increment(counters), only).where { keys }.commit.rows_affected
      end
      total
    end

    private def binds_of(only : RowCondition?) : Int32
      only ? only.binds : 0
    end

    # *statement* (an UPDATE or DELETE) with *only* ANDed to its WHERE.
    private def narrowed(statement, only : RowCondition?)
      return statement unless only
      condition = only.condition
      statement.where { condition }
    end

    # Yields, for each chunk of *ids* whose values fit the bind limit beside *reserved* others, the condition
    # selecting those rows: `key IN (...)`, or for a composite key one `a = ? AND b = ?` per row, ORed.
    private def each_keys_condition(ids : Array, reserved : Int32, &) : Nil
      columns = T.primary_key_columns.map { |name| declared_table.fetch_column(name).expression.as(Expression::BaseColumn) }
      {% if T.has_method?(:_cql_composite_key) %}
        size = {(adapter.dialect.max_bind_params - reserved) // columns.size, 1}.max
        ids.uniq.each_slice(size) do |chunk|
          yield IdChunks.any_of(chunk.map { |key| key_condition(columns, key) })
        end
      {% else %}
        IdChunks.each(ids, adapter.dialect.max_bind_params - reserved) { |chunk| yield columns.first.in(chunk) }
      {% end %}
    end

    private def key_condition(columns : Array(Expression::BaseColumn), key : Tuple) : Expression::ConditionBuilder
      columns.map_with_index { |column, index| column == IdChunks.bound(key[index]) }.reduce { |all, one| all & one }
    end

    private def check_update_columns(attrs : Hash(Symbol, DB::Any), action : String) : Nil
      raise ArgumentError.new("#{action} needs at least one column") if attrs.empty?
      if key = T.primary_key_columns.find { |column| attrs.has_key?(column) }
        raise ArgumentError.new("#{action} cannot change the primary key #{key} of #{T.name}: the rows are updated by key")
      end
      declared = declared_table
      attrs.each_key { |name| declared.fetch_column(name).writable! }
    end

    # A counter must be a number: SQLite would turn a text column's value into one.
    private def check_numeric_columns(names : Array(Symbol)) : Nil
      declared = declared_table
      names.each do |name|
        type = declared.fetch_column(name).strict_type
        next if type <= Number || type.to_s == "CQL::Decimal"
        raise ArgumentError.new("update_counters needs a numeric column: #{T.name}.#{name} is #{type}")
      end
    end

    private def with_version_bump(counters : Hash(Symbol, Int64)) : Hash(Symbol, Int64)
      declared_table.version_columns.each { |column| counters = counters.merge({column.name => 1_i64}) unless counters.has_key?(column.name) }
      counters
    end

    def insert_all(rows : Array, batch_size : Int32? = nil)
      bulk(rows).call(batch_size)
    end

    def upsert_all(rows : Array, on_conflict : Symbol | Array(Symbol), update : Array(Symbol)? = nil, batch_size : Int32? = nil)
      target = on_conflict.is_a?(Symbol) ? [on_conflict] : on_conflict
      bulk(rows, BulkInsert::Conflict.new(target, update)).call(batch_size)
    end

    private def bulk(rows, conflict : BulkInsert::Conflict? = nil)
      {% begin %}
      {%
        # The key type is declared by the model that includes `Model`: see `ColumnCheck.associations!`
        model = T.superclass.subclasses.find { |type| type.stringify == T.stringify }
        raise "CQL: cannot find the class #{T} names among #{T.superclass}'s subclasses" unless model
        pk = ([model] + model.ancestors).find(&.constant(:CQL_PRIMARY_KEY_TYPE)).constant(:CQL_PRIMARY_KEY_TYPE).resolve
      %}
      generate_id = {% if pk == UUID %}
                      -> { UUID.random.to_s.as(DB::Any) }
                    {% elsif pk == String %}
                      -> { CQL::ULIDCompat.generate.as(DB::Any) }
                    {% else %}
                      nil
                    {% end %}
      values = rows.map { |row| T.cql_bindings(row) }
      BulkInsert.new(schema, table, values, generate_id, conflict, T.primary_key_columns.first, T.name)
      {% end %}
    end

    def touch_all(ids : Array, *fields, time : Time = Time.utc) : Int64
      return 0_i64 if ids.empty?
      names = fields.empty? ? [:updated_at] : fields.to_a
      attrs = {} of Symbol => DB::Any
      declared = declared_table
      names.each do |name|
        declared.fetch_column(name)
        attrs[name] = time
      end
      total = 0_i64
      each_keys_condition(ids, attrs.size) do |keys|
        total += update.set(attrs).where { keys }.commit.rows_affected
      end
      total
    end

    def transaction(**options, &)
      schema.transaction(**options) { |tx| yield tx }
    end

    macro method_missing(call)
      query.{{call}}
    end
  end

  module Bindable
    macro included
      @[DB::Field(ignore: true)]
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      getter binding : CQL::Binding? = nil

      @[DB::Field(ignore: true)]
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @cql_readonly : Bool = false

      # Whether `save`, `update!`, `touch`, `delete!` and `restore!` raise `CQL::ReadOnlyRecord`: the record was read
      # through a `readonly` relation, or marked with `readonly!`.
      def readonly? : Bool
        @cql_readonly
      end

      # Marks the record read-only (see `readonly?`). `reload!` still reads it.
      def readonly! : self
        @cql_readonly = true
        self
      end

      # :nodoc:
      def check_writable!(action : String) : Nil
        if action != "delete" && destroyed? && _cql_key.nil?
          raise CQL::DestroyedRecord.new("#{self.class.name} was deleted: cannot #{action} it (a save would insert the row again)")
        end
        return unless @cql_readonly
        raise CQL::ReadOnlyRecord.new("#{self.class.name} is read-only (read through `readonly` or marked with " \
                                      "`readonly!`): cannot #{action} it")
      end

      def with_binding(value : CQL::Binding?) : self
        if previous = @binding
          if value.nil? || !previous.same?(value)
            raise CQL::Error.new("Cannot attach a record to a different binding")
          end
        end
        @binding = value
        self
      end

      # :nodoc:
      def persistence_model
        CQL::ActiveRecord::BoundModel({{@type}}).new(@binding)
      end

      # :nodoc:
      def persistence_schema : CQL::Schema
        persistence_model.schema
      end

      # :nodoc: Preload batches must belong to a single execution context.
      def self.preload_binding(records : Array(self)) : CQL::Binding?
        binding = records.first?.try(&.binding)
        unless records.all? { |record| record.binding == binding }
          raise CQL::Error.new("Cannot preload records from different bindings")
        end
        binding
      end

      def self.on(target : DB::Database | DB::Connection | DB::Transaction)
        on(CQL::Binding.new(target))
      end

      def self.on(binding : CQL::Binding?)
        CQL::ActiveRecord::BoundModel(self).new(binding)
      end

      def self.insert(target)
        on(target).insert
      end

      def self.update(target)
        on(target).update
      end

      def self.delete(target)
        on(target).delete
      end
    end
  end
end
