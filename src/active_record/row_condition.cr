module CQL
  module ActiveRecord
    # :nodoc:
    # The WHERE of a relation, repeated by `update_all`, `update_counters` and `delete_all` in the statement that writes
    # the keys they read: a row that another transaction changed in between, so that it no longer matches, is not written.
    struct RowCondition
      getter condition : ::Expression::ConditionBuilder
      # How many values it binds, which the keys of a chunk leave room for.
      getter binds : Int32

      def initialize(@condition : ::Expression::ConditionBuilder, @binds : Int32)
      end

      # *query*'s condition, or nil when it has none or a write on its table alone cannot repeat it: it names other tables
      # or aliases, holds a sub-query (MySQL refuses one on the table it writes) or raw SQL (whose value may differ the
      # second time, `random()`), or binds so many values that few keys would fit beside them.
      def self.of(query : CQL::Query) : RowCondition?
        condition = query.where.try(&.condition)
        return unless condition && single_table?(query) && repeatable?(condition)

        table = query.query_tables.first_value[:table]
        builder = ::Expression::ConditionBuilder.new(condition)
        binds = CQL::Delete.new(query.schema).from(table.table_name).where { builder }.to_sql[1].size
        new(builder, binds) if binds <= query.schema.adapter.dialect.max_bind_params // 2
      end

      private def self.single_table?(query : CQL::Query) : Bool
        return false if query.joins? || query.ctes? || query.query_tables.size != 1
        name, info = query.query_tables.first
        !info[:table].is_a?(CQL::DerivedTable) && info[:table].table_name.to_s == name
      end

      private def self.repeatable?(node : ::Expression::And | ::Expression::Or) : Bool
        repeatable?(node.left) && repeatable?(node.right)
      end

      private def self.repeatable?(node : ::Expression::Not) : Bool
        repeatable?(node.condition)
      end

      private def self.repeatable?(node : ::Expression::Condition) : Bool
        case node
        when ::Expression::Compare, ::Expression::Between, ::Expression::InCondition, ::Expression::Like,
             ::Expression::NotLike, ::Expression::EqualsIgnoreCase, ::Expression::EscapedLike, ::Expression::IsNull,
             ::Expression::IsNotNull, ::Expression::Is, ::Expression::IsNot, ::Expression::JsonEquals,
             ::Expression::JsonContains, ::Expression::GeoWithin
          true
        else
          false
        end
      end
    end
  end
end
