require "./expressions"
require "./condition_builder"
require "./aggregator_builder"
require "../query" # a HavingBuilder is made by its query; this require also keeps CQL's load order

module Expression
  # The aggregates a `having { }` block compares. Columns are resolved by the query the block belongs to
  # (`CQL::Query#column_expression`), so a name means in HAVING what it means in the query's other clauses.
  class HavingBuilder
    alias ColumnResolver = (Symbol | String) -> Expression::Column

    def initialize(@column : ColumnResolver)
    end

    def count(column : Symbol | String)
      aggregate(Count, column)
    end

    def max(column : Symbol | String)
      aggregate(Max, column)
    end

    def min(column : Symbol | String)
      aggregate(Min, column)
    end

    def avg(column : Symbol | String)
      aggregate(Avg, column)
    end

    def sum(column : Symbol | String)
      aggregate(Sum, column)
    end

    private def aggregate(klass, column : Symbol | String)
      AggregateBuilder.new(klass.new(@column.call(column)))
    end
  end
end
