require "./strategy"
require "./scan"

module CQL
  module Sharding
    # A sharded table's key: the column whose value picks the shard, and how.
    record Key, column : Symbol, strategy : Strategy

    # :nodoc:
    # What a statement touches, for routing: each table it reads or writes with the WHERE of the (sub-)statement it
    # appears in, the columns it sets (table, column), and for an insert the table, its columns in order and one array of values per
    # row (nil for an insert from a query).
    class Scope
      getter reads : Array({Symbol, Expression::Condition?})
      getter written : Array({Symbol, Symbol})
      getter inserted : Symbol?
      getter columns : Array(Symbol)?
      getter rows : Array(Array(DB::Any))?

      def initialize(@reads, @written = [] of {Symbol, Symbol}, @inserted = nil, @columns = nil, @rows = nil)
      end
    end

    # :nodoc:
    # The shards a WHERE leaves for one table's key: nil when the key is not constrained (any shard), else the shards
    # its rows can be on (empty when the condition matches no key at all, such as `key IN ()`).
    class KeyFinder
      # How many ORs enclose the condition being read: a contradiction inside one is just a false branch.
      @or_depth = 0

      def initialize(@table : Symbol, @key : Key)
      end

      # Two keys on different shards ANDed (a self-join of `a.key = 1 AND b.key = 2`, or a contradiction) are refused:
      # read alone, each side's rows are on its own shard.
      def shards(node : Expression::And) : Array(Symbol)?
        left, right = shards(node.left), shards(node.right)
        return right if left.nil?
        return left if right.nil?
        both = left & right
        if both.empty? && !left.empty? && !right.empty? && @or_depth.zero?
          raise CrossShardError.new(left.first, right.first, "the same condition's key of :#{@table} also picks")
        end
        both
      end

      def shards(node : Expression::Or) : Array(Symbol)?
        @or_depth += 1
        left, right = begin
          {shards(node.left), shards(node.right)}
        ensure
          @or_depth -= 1
        end
        return if left.nil? || right.nil?
        left | right
      end

      def shards(node : Expression::Compare) : Array(Symbol)?
        return unless node.operator == "=" && key?(node.left)
        for(node.right)
      end

      def shards(node : Expression::CompareCondition) : Array(Symbol)?
        return unless node.operator == "="
        left, right = node.left, node.right
        if left.is_a?(Expression::BaseColumn) && key?(left) && !right.is_a?(Expression::Node)
          for(right)
        elsif right.is_a?(Expression::BaseColumn) && key?(right) && !left.is_a?(Expression::Node)
          for(left)
        end
      end

      def shards(node : Expression::InCondition) : Array(Symbol)?
        return unless key?(node.column)
        node.values.compact_map { |value| @key.strategy.shard_for(value) unless value.nil? }.uniq!
      end

      def shards(node : Expression::Between) : Array(Symbol)?
        return unless key?(node.column)
        return if node.low.nil? || node.high.nil?
        @key.strategy.shards_between(node.low, node.high)
      end

      # Any other condition (a NOT, a LIKE, a sub-query) says nothing about where the key's rows are.
      def shards(node : Expression::Condition) : Array(Symbol)?
      end

      private def for(value : DB::Any) : Array(Symbol)
        value.nil? ? [] of Symbol : [@key.strategy.shard_for(value)]
      end

      private def key?(column : Expression::BaseColumn) : Bool
        declared = column.column
        declared.name == @key.column && declared.table.try(&.table_name) == @table
      end
    end

    # :nodoc:
    def self.shard_for(schema : Schema, source : ShardedSource, scope : Scope) : Symbol?
      explicit = Context.shard
      keyed = keyed_reads(schema, scope)
      keyed.concat(keyed_rows(schema, scope, explicit))
      return explicit if keyed.empty?
      chosen = pinned(keyed, explicit)
      raise CrossShardError.new(explicit, chosen, "CQL.connected_to chose") if explicit && explicit != chosen
      source.source(chosen)
      chosen
    end

    private def self.keyed_reads(schema : Schema, scope : Scope) : Array({Symbol, Key, Array(Symbol)?})
      scope.reads.compact_map do |table, condition|
        schema.shard_key(table).try do |key|
          refuse_key_change(table, key, scope.written)
          {table, key, condition.try { |where| KeyFinder.new(table, key).shards(where) }}
        end
      end
    end

    # An insert whose rows do not give the key (an INSERT ... SELECT, or rows without the column) goes to the explicit
    # shard only: the shard of the rows it reads says nothing about the rows it writes.
    private def self.keyed_rows(schema : Schema, scope : Scope, explicit : Symbol?) : Array({Symbol, Key, Array(Symbol)?})
      table = scope.inserted
      key = table.try { |name| schema.shard_key(name) }
      return [] of {Symbol, Key, Array(Symbol)?} unless table && key
      refuse_key_change(table, key, scope.written)
      shards = insert_shards(table, key, scope)
      refuse_spread_rows(table, shards)
      shards ||= explicit.try { |shard| [shard] } || raise ShardKeyMissingError.new(table, key.column, key.strategy.shards)
      [{table, key, shards.as(Array(Symbol)?)}]
    end

    # The one shard the keys pick. A table whose key the statement leaves open goes with the others (tables sharded
    # alike are co-located), as does one whose key matches nothing (`key IN ()`); when no key picks a single shard, the
    # explicit shard does if every key allows it. A key whose shards leave out the chosen one is refused.
    private def self.pinned(keyed : Array({Symbol, Key, Array(Symbol)?}), explicit : Symbol?) : Symbol
      chosen = nil
      chooser = nil
      keyed.each do |table, _, shards|
        next unless shards && shards.size == 1
        shard = shards.first
        if previous = chosen
          raise CrossShardError.new(previous, shard, "the key of :#{chooser} picks") if previous != shard
        end
        chosen, chooser = shard, table
      end
      chosen ||= explicit if explicit && keyed.all? { |_, _, shards| shards.nil? || shards.empty? || shards.includes?(explicit) }
      chosen ||= keyed.find { |_, _, shards| shards.try(&.empty?) }.try { |_, key, _| explicit || key.strategy.shards.first }
      unless chosen
        table, key, shards = keyed.find { |_, _, shards| shards } || keyed.first
        raise CrossShardError.new(explicit, shards.first, "CQL.connected_to chose") if explicit && shards && !shards.empty?
        raise ShardKeyMissingError.new(table, key.column, shards || key.strategy.shards)
      end
      keyed.each do |table, _, shards|
        next if shards.nil? || shards.empty? || shards.includes?(chosen)
        raise CrossShardError.new(chosen, shards.first, "the key of :#{table} does not reach")
      end
      chosen
    end

    # The shard of every inserted row: an insert of rows without the key, or from a query, is not placed by the key.
    private def self.insert_shards(table : Symbol, key : Key, scope : Scope) : Array(Symbol)?
      index = scope.columns.try(&.index(key.column))
      rows = scope.rows
      return if index.nil? || rows.nil? || rows.empty?
      shards = rows.map do |row|
        value = row[index]
        raise ArgumentError.new("A row for the sharded table :#{table} has a nil :#{key.column}") if value.nil?
        key.strategy.shard_for(value)
      end
      shards.uniq!
    end

    private def self.refuse_spread_rows(table : Symbol, shards : Array(Symbol)?) : Nil
      return unless shards && shards.size > 1
      raise CrossShardError.new(shards[0], shards[1], "an earlier row of this insert into :#{table} goes to")
    end

    private def self.refuse_key_change(table : Symbol, key : Key, written : Array({Symbol, Symbol})) : Nil
      return unless written.includes?({table, key.column})
      raise ArgumentError.new("Refused an update of :#{table}.#{key.column}, its shard key: a new value can belong to " \
                              "another shard, and CQL does not move rows between shards (insert a copy there, then delete this one)")
    end
  end
end
