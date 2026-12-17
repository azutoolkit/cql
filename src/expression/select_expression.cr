require "./base_expression"

module Expression
  # A selectable value that is not a plain column (aggregate, window function),
  # optionally aliased: `<expression> AS alias`.
  abstract class SelectExpression < Condition
    getter as_name : Symbol?

    def initialize(@as_name : Symbol? = nil)
    end
  end

  # A column under another name in the select list: `table.column AS alias`. Without a name it is the column itself,
  # kept where it stands even when it repeats (an eager load's row layout).
  class AliasedColumn < SelectExpression
    getter column : BaseColumn

    def initialize(@column : BaseColumn, as_name : Symbol? = nil)
      super(as_name)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end
end
