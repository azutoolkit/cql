module CQL
  module ActiveRecord
    module Queryable
      # Aggregates per group (`Post.group(:status).grouped_count`), and `calculate`, which names the aggregate.
      class QueryBuilder(T)
        CALCULATIONS = %i[count sum average minimum maximum]

        # The rows of each group, or the non-NULL values of *column*, keyed by the group's value:
        # `Post.group(:status).grouped_count # => {"draft" => 2, "live" => 5}`.
        #
        # The key is read as *keys* (`DB::Any` when not given): one type for one group column, a `Tuple` type for
        # several (`group(:status, :year).grouped_count(keys: Tuple(String, Int32))`); a nilable type (`String?`)
        # when a group column holds NULL. `where`, `having`, `limit` and `offset` apply to the groups, which come in
        # the relation's order on group columns (an order on another column, such as a `default_scope`'s, is left
        # out: the database would refuse it). The relation's `select` and `distinct` are replaced. Raises
        # `ArgumentError` when the relation is not grouped, or groups by a different number of columns than *keys* has.
        def grouped_count(column : Symbol = :*, *, keys : K.class) : Hash(K, Int64) forall K
          grouped(keys, Int64, &.count(column)).transform_values { |count| count || 0_i64 }
        end

        # :ditto:
        def grouped_count(column : Symbol = :*) : Hash(DB::Any, Int64)
          grouped_count(column, keys: DB::Any)
        end

        {% for aggregate in [{:sum, :sum}, {:minimum, :min}, {:maximum, :max}, {:average, :avg}] %}
          # The {{aggregate[0].id}} of *column* for each group, keyed as in `grouped_count`; nil for a group whose
          # values are all NULL. The value is read as *as*: `Int64 | Int32 | Float64` when not given, which fits SQLite and
          # sums, averages and extremes of integers on PostgreSQL; MySQL's sums and averages, and those of a decimal
          # column, are decimals, read with `as: BigDecimal` (`require "cql/decimal"`).
          def grouped_{{aggregate[0].id}}(column : Symbol, *, keys : K.class, as kind : V.class) : Hash(K, V?) forall K, V
            grouped(keys, kind, &.{{aggregate[1].id}}(column))
          end

          # :ditto:
          def grouped_{{aggregate[0].id}}(column : Symbol, *, keys : K.class) : Hash(K, (Int64 | Int32 | Float64)?) forall K
            grouped_{{aggregate[0].id}}(column, keys: keys, as: Int64 | Int32 | Float64)
          end

          # :ditto:
          def grouped_{{aggregate[0].id}}(column : Symbol, *, as kind : V.class) : Hash(DB::Any, V?) forall V
            grouped_{{aggregate[0].id}}(column, keys: DB::Any, as: kind)
          end

          # :ditto:
          def grouped_{{aggregate[0].id}}(column : Symbol) : Hash(DB::Any, (Int64 | Int32 | Float64)?)
            grouped_{{aggregate[0].id}}(column, keys: DB::Any, as: Int64 | Int32 | Float64)
          end
        {% end %}

        # The aggregate named by *operation* (one of `CALCULATIONS`) over the relation:
        # `Post.calculate(:sum, :views)` is `Post.sum(:views)`. Raises `ArgumentError` for another name, and when
        # *column* is `:*` for anything but `:count`, and on a grouped relation (use the `grouped_` methods there).
        # As `sum`, `min`, `max` and `avg`, an empty relation gives 0.
        def calculate(operation : Symbol, column : Symbol = :*) : Int64 | Int32 | Float64
          if @query.group_by?
            raise ArgumentError.new("calculate on a grouped relation: use grouped_count, grouped_sum, ... for a value per group")
          end
          unless operation.in?(CALCULATIONS)
            raise ArgumentError.new("Unknown calculation #{operation.inspect}: use #{CALCULATIONS.join(", ")}")
          end
          return count(column) if operation == :count
          raise ArgumentError.new("#{operation} needs a column") if column == :*

          case operation
          when :sum     then sum(column)
          when :minimum then min(column)
          when :maximum then max(column)
          else               avg(column)
          end
        end

        # The group columns, then one aggregate, read row by row into a Hash.
        private def grouped(keys : K.class, kind : V.class, & : CQL::Query ->) : Hash(K, V?) forall K, V
          query = aggregate_query
          group = query.group_by? ? query.group_by : raise ArgumentError.new("grouped aggregates need a group: call group(...) first")
          check_group_keys!(keys, group.size)
          query.unscope(:select, :distinct)
          query.order_by.select! { |column, _| group.includes?(column) } if query.order_by?
          query.columns.concat(group)
          yield query
          query.plain_aggregates if plain_number?(kind)

          result = {} of K => V?
          query.each_row { |rows| result[read_group_key(rows, keys)] = rows.read(Union(V, Nil)) }
          result
        end

        private def check_group_keys!(keys : K.class, size : Int32) : Nil forall K
          expected = {% if K < Tuple %} {{ K.type_vars.size }} {% else %} 1 {% end %}
          return if expected == size
          raise ArgumentError.new("The relation groups by #{size} columns: pass keys: a Tuple type of #{size} types (keys: #{keys})")
        end

        private def read_group_key(rows : DB::ResultSet, keys : K.class) : K forall K
          {% if K < Tuple %}
            { {% for type in K.type_vars %} rows.read({{ type }}), {% end %} }
          {% else %}
            rows.read(K)
          {% end %}
        end
      end
    end
  end
end
