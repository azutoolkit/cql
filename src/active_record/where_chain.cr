module CQL
  module ActiveRecord
    module Queryable
      class QueryBuilder(T)
        # With no arguments `where` starts a negated or association condition:
        # `where.not(role: "guest")`, `where.missing(:posts)`, `where.associated(:posts)`.
        def where
          WhereChain(T, typeof(self)).new(@query, @preload_specs)
        end

        # The rows of this relation or of *other*: `User.where(role: "admin").or(User.where(active: false))`.
        # The two may differ only in their WHERE and HAVING conditions (raises `ArgumentError` otherwise);
        # a side with no condition selects every row, so the result has none either. WHERE and HAVING are
        # combined each on its own: `a.or(b)` is `WHERE (a.where OR b.where) HAVING (a.having OR b.having)`.
        def or(other : QueryBuilder(T)) : self
          combined(other) { |left, right| left && right ? Expression::Or.new(left, right) : nil }
        end

        # The rows of both this relation and *other*, which may differ only in their WHERE and HAVING conditions.
        def and(other : QueryBuilder(T)) : self
          combined(other) { |left, right| left && right ? Expression::And.new(left, right) : left || right }
        end

        private def combined(other : QueryBuilder(T), & : Expression::Condition?, Expression::Condition? -> Expression::Condition?) : self
          unless @query.schema.binding == other.query.schema.binding
            raise CQL::Error.new("Cannot combine relations with different bindings")
          end
          mine, theirs = structure_sql(@query), structure_sql(other.query)
          unless mine == theirs
            raise ArgumentError.new("or/and need relations that differ only in where and having: #{mine[0]} is not #{theirs[0]}")
          end
          unless @query.eager_loads == other.query.eager_loads
            raise ArgumentError.new("or/and need relations that differ only in where and having: eager_load #{@query.eager_loads} is not #{other.query.eager_loads}")
          end
          unless @preload_specs == other.@preload_specs
            raise ArgumentError.new("or/and need relations that differ only in where and having: preload #{@preload_specs} is not #{other.@preload_specs}")
          end
          new_where = yield @query.where.try(&.condition), other.query.where.try(&.condition)
          new_having = yield @query.having.try(&.condition), other.query.having.try(&.condition)
          clone_builder.tap do |builder|
            builder.query.where = new_where.try { |condition| Expression::Where.new(condition) }
            builder.query.having = new_having.try { |condition| Expression::Having.new(condition) }
            builder.query.readonly = readonly? || other.readonly?
            builder.query.strict_loading = CQL::Query.combined_strict_loading(query.strict_loading, other.query.strict_loading)
          end
        end

        # Everything but the conditions `or` and `and` combine.
        private def structure_sql(query : CQL::Query) : {String, Array(DB::Any)}
          query.clone.unscope(:where, :having).to_sql
        end

        # The conditions `where` with no arguments offers; each returns a new relation of type *B*. It keeps the
        # relation's parts, not the relation: an instance variable of a class type would widen *B* to its subclasses.
        struct WhereChain(T, B)
          def initialize(@query : CQL::Query, @preload_specs : Array(Array(Symbol)))
          end

          # Leaves out the rows matching all of *fields*: `where.not(role: "guest", active: false)` is
          # `NOT (role = ? AND active = ?)`. As in SQL, a row whose column is NULL matches neither the
          # condition nor its negation, so it is left out too; `where.not(role: nil)` keeps the rows whose role is not NULL.
          def not(**fields) : B
            ColumnCheck.keys!(T, fields)
            relation.tap(&.query.where_not(**T.cql_normalized(fields)))
          end

          # :ditto:
          def not(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any))) : B
            relation.tap(&.query.where_not(conditions))
          end

          # Leaves out the rows the typed block matches: `where.not { (age < 18) | (role == "guest") }`.
          def not(&) : B
            columns = T.cql_columns
            condition = with columns yield columns
            relation.tap(&.query.where_not(condition))
          end

          # The rows with no associated row: a LEFT JOIN with the association's key IS NULL. Like `left_joins`, it
          # raises when the association's table is already in the query (joined, or the model's own table).
          #
          # Literal names are checked when the program compiles, Strings when the call runs.
          def missing(association : T::Association, *associations : T::Association) : B
            missing_rows({association} + associations)
          end

          # :ditto:
          def missing(association : String, *associations : String) : B
            missing_rows({association} + associations)
          end

          # :ditto:
          def missing(association : T::Association) : B
            missing_rows({association})
          end

          # :ditto:
          def missing(association : String) : B
            missing_rows({association})
          end

          private def missing_rows(associations) : B
            associations.reduce(relation) do |joined, association|
              table, key, _on = T.cql_association(T.cql_association_name(association))
              joined.left_joins(association).tap(&.query.where_null("#{table}.#{key}"))
            end
          end

          # The rows with at least one associated row: an INNER JOIN, so a `has_many` repeats a row for each
          # associated one (add `distinct` to read each once).
          def associated(association : T::Association, *associations : T::Association) : B
            associated_rows({association} + associations)
          end

          # :ditto:
          def associated(association : String, *associations : String) : B
            associated_rows({association} + associations)
          end

          # :ditto:
          def associated(association : T::Association) : B
            associated_rows({association})
          end

          # :ditto:
          def associated(association : String) : B
            associated_rows({association})
          end

          private def associated_rows(associations) : B
            associations.reduce(relation) { |joined, association| joined.joins(association) }
          end

          private def relation : B
            B.new(@query.clone, T, @preload_specs.dup)
          end
        end
      end
    end
  end
end
