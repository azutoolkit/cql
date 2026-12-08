module CQL
  # What UPDATE and DELETE share: hash-style `where` on the statement's own table, with chained
  # calls ANDed together.
  module StatementConditions
    # A raw SQL fragment with bound `?` / `:name` values (`sql` must be a literal).
    def where(__sql sql : String, *positional, **named)
      merge_where(Expression::Raw.build(sql, positional, named))
      self
    end

    # Conditions on the statement's table, ANDed together: `where(id: 1, active: false)`.
    # nil is `IS NULL`, an array `IN`, a range its bounds.
    def where(**fields)
      where_all(fields)
    end

    # The same, from a hash of column => value.
    def where(attr : Hash(Symbol, DB::Any))
      where_all(attr)
    end

    private def where_all(fields) : self
      conditions = [] of Expression::Condition
      fields.each { |field, value| conditions << condition_for(field, value) }
      merge_where(Expression::Predicate.all(conditions))
      self
    end

    private def condition_for(field : Symbol, value) : Expression::Condition
      column = Expression::Column.new(find_column(field))
      # UUIDs are compared as text, the form they are stored in.
      Expression::Predicate.for(column, value.is_a?(UUID) ? value.to_s : value)
    end

    # Chained `where` calls are ANDed together, matching `Query#where`.
    private def merge_where(condition : Expression::Condition) : Nil
      @where = if existing = @where
                 Expression::Where.new(Expression::And.new(existing.condition, condition))
               else
                 Expression::Where.new(condition)
               end
    end
  end
end
