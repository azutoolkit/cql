require "./comparison_operators"
require "./logical_operators"

module Expression
  # The condition a `column => value` pair of a hash-style `where` stands for:
  # `IS NULL` for nil, `IN` for an array, bounds for a range, equality otherwise.
  module Predicate
    def self.for(column : BaseColumn, value : Nil) : Condition
      IsNull.new(column)
    end

    def self.for(column : BaseColumn, value : Array) : Condition
      InCondition.new(column, value)
    end

    # Enum members are bound as `CQL::EnumStorage` stores them in the column: name or number.
    def self.for(column : BaseColumn, value : Array(Enum)) : Condition
      InCondition.new(column, value.map { |member| CQL::EnumStorage.value(member, column.column) })
    end

    # :ditto:
    def self.for(column : BaseColumn, value : Enum) : Condition
      Compare.new(column, "=", CQL::EnumStorage.value(value, column.column))
    end

    def self.for(column : BaseColumn, value : Range) : Condition
      low, high = value.begin, value.end
      return Between.new(column, low.as(DB::Any), high.as(DB::Any)) unless low.nil? || high.nil? || value.excludes_end?

      bounds = [] of Condition
      bounds << Compare.new(column, ">=", low.as(DB::Any)) unless low.nil?
      bounds << Compare.new(column, value.excludes_end? ? "<" : "<=", high.as(DB::Any)) unless high.nil?
      bounds.reduce { |all, bound| And.new(all, bound) }
    rescue Enumerable::EmptyError
      raise ArgumentError.new("A range condition needs at least one bound")
    end

    def self.for(column : BaseColumn, value) : Condition
      Compare.new(column, "=", value.as(DB::Any))
    end

    # Every pair ANDed together, in order.
    def self.all(conditions : Array(Condition)) : Condition
      raise ArgumentError.new("where needs at least one condition") if conditions.empty?
      conditions.reduce { |all, condition| And.new(all, condition) }
    end
  end
end
