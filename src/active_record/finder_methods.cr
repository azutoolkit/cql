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
          build(attribute_hash(fields))
        end

        # :ditto:
        def build(fields : Hash(Symbol, DB::Any)) : T
          T.from_hash(creation_attributes(fields)).with_binding(@query.schema.binding)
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
          attributes = attribute_hash(fields)
          created = nil
          @query.schema.atomically { created = persistence_model.create!(creation_attributes(attributes)) }
          created || raise CQL::Error.new("#{T.name}: create_or_find_by's transaction was rolled back")
        rescue ex : CQL::RecordNotUnique
          where(condition_hash(attributes.not_nil!)).first || raise ex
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
