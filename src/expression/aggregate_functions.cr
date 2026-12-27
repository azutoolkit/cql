require "./select_expression"

module Expression
  # Base of the aggregate functions. Each wraps a single column; the alias is
  # only rendered in the SELECT list, never inside HAVING.
  abstract class AggregateFunction < SelectExpression
    getter column : BaseColumn

    def initialize(@column : BaseColumn, as_name : Symbol? = nil)
      super(as_name)
    end
  end

  alias Aggregate = AggregateFunction

  # COUNT can count distinct values: `COUNT(DISTINCT column)`.
  class Count < AggregateFunction
    getter? distinct : Bool

    def initialize(column : BaseColumn, as_name : Symbol? = nil, @distinct : Bool = false)
      super(column, as_name)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  {% for name in %w[Max Min] %}
    class {{ name.id }} < AggregateFunction
      def accept(visitor : Visitor)
        visitor.visit(self)
      end
    end
  {% end %}

  # SUM and AVG can be asked for as a plain number: some databases answer them over integers as decimals.
  {% for name in %w[Avg Sum] %}
    class {{ name.id }} < AggregateFunction
      # Whether the result is read as an `Int64` (`Sum`) or a `Float64` (`Avg`).
      getter? plain : Bool = false
      protected setter plain

      # This aggregate asked for as a plain number, when the column holds integers: only a decimal keeps a decimal's
      # sum or average. A copy, since the clones of a query share their nodes.
      def as_plain : self
        return self unless @column.column.strict_type <= Int
        dup.tap(&.plain=(true))
      end

      def accept(visitor : Visitor)
        visitor.visit(self)
      end
    end
  {% end %}
end
