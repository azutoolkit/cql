module CQL
  module ActiveRecord
    module Queryable
      # Finders that take one record, and the ones that build or create a record from the relation.
      class QueryBuilder(T)
        # A record, with `LIMIT 1` and no order added (as `first`): `Post.where(draft: true).take`.
        def take : T?
          first
        end

        # Up to *n* records, with `LIMIT n` and no order added.
        def take(n : Int) : Array(T)
          first(n)
        end

        # The last *n* records, in the relation's order: the loaded ones, else `ORDER BY` reversed (the primary key
        # breaking ties) with `LIMIT n`, read back in order. A limit, offset, grouping or DISTINCT decides which rows
        # there are, so such a relation reads its rows and keeps the last *n*.
        def last(n : Int) : Array(T)
          last_of(n, memo, &.all)
        end

        # The loaded rows' last *n*, else the reversed window read by *read* (a builder's own `all`), else all rows'.
        protected def last_of(n : Int, loaded : Array(U)?, & : self -> Array(U)) : Array(U) forall U
          raise ArgumentError.new("last(n) needs a non-negative n, got #{n}") if n < 0
          return loaded.last(n) if loaded
          reversed_window(n).try { |window| yield(window).reverse } || (yield self).last(n)
        end

        # The relation with its order reversed and `LIMIT n`, or nil when it cannot be reversed.
        protected def reversed_window(n : Int) : self?
          return if reshapes_rows?(@query)
          reversed_for_last(@query).try { |reversed| self.class.new(reversed.limit(n.to_i32), @model_class, @preload_specs.dup) }
        end

        # The records with these primary keys, in the order the keys are given (each once); a key with no record is
        # skipped, and so is a key that is not a valid key of the model (a malformed UUID, an integer out of range).
        # Integer text is read as an integer key. Keys are read in chunks the database's parameter limit allows; after
        # `limit` or `offset` they are read in one statement, so the window applies to all of them, and more keys than
        # one statement can bind raise `ArgumentError`. `Post.find([3, 1])`, `Post.where(published: true).find(3, 1)`.
        def find(keys : Array) : Array(T)
          ids = keys.compact_map { |key| key_from(key) }.uniq!
          return [] of T if ids.empty?
          found = Hash(typeof(T.id_from(0).not_nil!), T).new
          budget = Math.max(1, @query.schema.adapter.dialect.max_bind_params - @query.to_sql[1].size - 1)
          if @query.limit || @query.offset
            # A window applies to the matching rows as a whole, so it needs one statement.
            raise ArgumentError.new("find(keys) after limit or offset takes at most #{budget} keys, got #{ids.size}") if ids.size > budget
            where_primary_key(ids.map { |id| IdChunks.bound(id) }).all.each { |record| record.id.try { |id| found[id] = record } }
          else
            IdChunks.each(ids, budget) do |chunk|
              where_primary_key(chunk).all.each { |record| record.id.try { |id| found[id] = record } }
            end
          end
          ids.compact_map { |id| found[id]? }
        end

        # :ditto:
        def find(first, second, *rest) : Array(T)
          find([first, second, *rest])
        end

        # *key* as the model's key, or nil when it cannot be one: integer text is read as an integer,
        # and an integer out of the key type's range matches nothing.
        private def key_from(key)
          key = key.to_i64? || key if key.is_a?(String) && typeof(T.id_from(0).not_nil!) < Int
          T.id_from(key)
        rescue OverflowError
          nil
        end

        # As `find(keys)`, raising `DB::NoResultsError` naming the keys that have no record (after `limit` or
        # `offset`, a key whose record is outside the window has none).
        def find!(keys : Array) : Array(T)
          found = find(keys)
          ids = found.compact_map(&.id).to_set
          missing = keys.reject { |key| key_from(key).try { |id| ids.includes?(id) } }.uniq! { |key| key_from(key) || key }
          raise DB::NoResultsError.new("No records found with #{T.primary_key_column} in #{missing.join(", ")}") unless missing.empty?
          found
        end

        # :ditto:
        def find!(first, second, *rest) : Array(T)
          find!([first, second, *rest])
        end

        # As `take`, raising `DB::NoResultsError` when there is none.
        def take! : T
          first!
        end

        # The one matching record: raises `DB::NoResultsError` when there is none and `CQL::SoleRecordExceeded`
        # when there are more (it reads at most two rows).
        def sole : T
          records = limited_to(2).all
          raise DB::NoResultsError.new("No records found") if records.empty?
          raise CQL::SoleRecordExceeded.new("#{T.name}: expected one record, found more") if records.size > 1
          records.first
        end

        # `where(**fields).sole`.
        def find_sole_by(**fields) : T
          where(**fields).sole
        end

        # :ditto:
        def find_sole_by(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any))) : T
          where(conditions).sole
        end

        # Attributes that `build`, `find_or_initialize_by`, `find_or_create_by` and `create_or_find_by` give a
        # new record, over the relation's own equality conditions: `Post.create_with(draft: true)`.
        # Successive calls merge; `create_with(nil)` drops them.
        def create_with(**attributes) : self
          ColumnCheck.keys!(T, attributes, ColumnCheck::Assignable)
          create_with(attribute_hash(attributes))
        end

        # :ditto:
        def create_with(attributes : Hash(Symbol, DB::Any)) : self
          clone_builder.tap do |builder|
            builder.query.create_with = (@query.create_with || {} of Symbol => DB::Any).merge(attributes)
          end
        end

        # :ditto:
        def create_with(attributes : Nil) : self
          clone_builder.tap(&.query.create_with = nil)
        end

        # A new, unsaved record holding the relation's equality conditions (`where(role: "admin")` gives
        # `role: "admin"`), then the `create_with` attributes, then *fields*; later ones win. The primary key
        # is never taken. Built with `from_hash`, so the model needs an initializer that takes no argument.
        def build(**fields) : T
          ColumnCheck.keys!(T, fields, ColumnCheck::Assignable)
          build(attribute_hash(fields))
        end

        # :ditto:
        def build(fields : Hash(Symbol, DB::Any)) : T
          T.from_hash(creation_attributes(fields)).with_binding(@query.schema.binding)
        end

        # As `build`, then yields the record so the block can set what the arguments cannot. A class model only:
        # a struct's block would get a copy.
        def build(**fields, & : T ->) : T
          CQL::ActiveRecord::BlockRecord.check!(T)
          record = build(**fields)
          yield record
          record
        end

        # The relation's first record, or a new unsaved one from `build(**fields)`.
        def first_or_initialize(**fields) : T
          first || build(**fields)
        end

        # As `first_or_initialize`, yielding a newly built record (never a found one) to the block. A class model only.
        def first_or_initialize(**fields, & : T ->) : T
          first || build(**fields) { |record| yield record }
        end

        # The relation's first record, or one built from `build(**fields)` and saved with `save`: validations and
        # callbacks run, so check `persisted?` (or `errors`) on the answer. Two callers can both miss and both
        # insert: use `create_or_find_by` with a unique index for that.
        def first_or_create(**fields) : T
          first || saved_record(build(**fields), raise_on_failure: false)
        end

        # As `first_or_create`, yielding a newly built record to the block before it is saved. A class model only.
        def first_or_create(**fields, & : T ->) : T
          first || saved_record(build(**fields) { |record| yield record }, raise_on_failure: false)
        end

        # As `first_or_create`, but saved with `save!`: an invalid record raises `CQL::RecordInvalid`.
        def first_or_create!(**fields) : T
          first || saved_record(build(**fields), raise_on_failure: true)
        end

        # As `first_or_create!`, yielding a newly built record to the block before it is saved. A class model only.
        def first_or_create!(**fields, & : T ->) : T
          first || saved_record(build(**fields) { |record| yield record }, raise_on_failure: true)
        end

        # The first record matching *fields*, or a new unsaved one from `build`: change it and call `save` to
        # run the validations and callbacks.
        def find_or_initialize_by(**fields) : T
          where(**fields).first || build(**fields)
        end

        # The first record matching *fields*, or one inserted with the relation's equality conditions, the
        # `create_with` attributes and *fields* (later ones win), as `create!` does: no validations or
        # callbacks, column defaults for the rest, and the row read back. Two callers can both miss and both
        # insert: use `create_or_find_by` with a unique index for that.
        def find_or_create_by(**fields) : T
          ColumnCheck.keys!(T, fields)
          where(**fields).first || persistence_model.create!(creation_attributes(attribute_hash(fields)))
        end

        # :ditto:
        def find_or_create_by(fields : Hash(Symbol, DB::Any)) : T
          where(condition_hash(fields)).first || persistence_model.create!(creation_attributes(fields))
        end

        # Inserts as `find_or_create_by` does, in a transaction (a savepoint inside an open one); when a unique
        # constraint refuses the row (`CQL::RecordNotUnique`), reads the row the relation and *fields* select
        # instead, and raises the error again if there is none. Needs a unique index on *fields*.
        def create_or_find_by(**fields) : T
          ColumnCheck.keys!(T, fields)
          attributes = attribute_hash(fields)
          created = nil
          @query.schema.atomically { created = persistence_model.create!(creation_attributes(attributes)) }
          created || raise CQL::Error.new("#{T.name}: create_or_find_by's transaction was rolled back")
        rescue ex : CQL::RecordNotUnique
          where(condition_hash(attributes.not_nil!)).first || raise ex
        end

        # A local, so a struct record keeps the id its save gives it.
        private def saved_record(record : T, *, raise_on_failure : Bool) : T
          raise_on_failure ? record.save! : record.save
          record
        end

        # The relation's equality conditions, then the `create_with` attributes, then *fields*.
        private def creation_attributes(fields : Hash(Symbol, DB::Any)) : Hash(Symbol, DB::Any)
          attributes = @query.equality_attributes(@query.schema.fetch_table(T.table, model: T.name))
          @query.create_with.try { |defaults| attributes.merge!(defaults) }
          attributes.merge!(fields)
        end

        private def attribute_hash(fields) : Hash(Symbol, DB::Any)
          attributes = {} of Symbol => DB::Any
          fields.each { |key, value| attributes[key] = value.as(DB::Any) }
          attributes
        end

        private def condition_hash(fields : Hash(Symbol, DB::Any)) : Hash(String | Symbol, DB::Any | Array(DB::Any))
          conditions = {} of String | Symbol => DB::Any | Array(DB::Any)
          fields.each { |key, value| conditions[key] = value }
          conditions
        end
      end
    end
  end
end
