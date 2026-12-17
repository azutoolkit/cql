module CQL
  module ActiveRecord
    # Primary keys as bound values for `WHERE id IN (...)` statements.
    module IdChunks
      # Yields *ids* (deduplicated, UUIDs as strings) in chunks of at most *size*.
      def self.each(ids : Array, size : Int32, &) : Nil
        ids.uniq.each_slice(size) do |chunk|
          yield chunk.map { |id| bound(id) }
        end
      end

      # *conditions* (at least one) ORed as a balanced tree: many composite keys nest log2(n) deep in the SQL, not n,
      # which a database's parser depth limit would refuse.
      def self.any_of(conditions : Array(::Expression::ConditionBuilder)) : ::Expression::ConditionBuilder
        raise ArgumentError.new("any_of needs at least one condition") if conditions.empty?
        return conditions.first if conditions.size == 1
        half = conditions.size // 2
        any_of(conditions[0, half]) | any_of(conditions[half..])
      end

      # *id* as a bound value: UUIDs as strings, as they are stored.
      def self.bound(id) : DB::Any
        id.is_a?(UUID) ? id.to_s.as(DB::Any) : id.as(DB::Any)
      end
    end
  end
end
