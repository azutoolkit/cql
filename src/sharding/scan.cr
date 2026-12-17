module CQL
  module Sharding
    # :nodoc:
    # Walks a statement's AST for routing: every table it reads or writes, each with the WHERE of the (sub-)statement
    # it appears in, through CTEs, sub-queries in FROM, `IN (SELECT ...)`, `EXISTS` and set operations, and the columns
    # an UPDATE sets.
    class Scan
      getter reads = [] of {Symbol, Expression::Condition?}
      getter written = [] of {Symbol, Symbol}

      def self.scope(statement : Expression::Node) : Scope
        scan = new
        scan.statement(statement)
        Scope.new(scan.reads, scan.written)
      end

      def statement(node : Expression::Query) : Nil
        condition = node.where.try(&.condition)
        node.ctes.each { |cte| statement(cte.statement) }
        node.from.tables.each { |table| table_read(table.table, condition) }
        node.joins.each do |join|
          table_read(join.table.table, condition)
          nested(join.condition)
        end
        condition.try { |where| nested(where) }
      end

      def statement(node : Expression::SetOperation) : Nil
        statement(node.left)
        statement(node.right)
      end

      def statement(node : Expression::Update) : Nil
        condition = node.where.try(&.condition)
        table = node.table.table.table_name
        @reads << {table, condition}
        node.setters.each { |setter| @written << {table, setter.column.column.name} }
        condition.try { |where| nested(where) }
      end

      def statement(node : Expression::Delete) : Nil
        condition = node.where.try(&.condition)
        @reads << {node.table.table.table_name, condition}
        node.using.try { |using| @reads << {using.table.table_name, condition} }
        condition.try { |where| nested(where) }
      end

      def statement(node : Expression::Insert) : Nil
        node.query.try { |query| statement(query) }
      end

      # Statements with no table (a raw statement) leave the shard to the fiber.
      def statement(node : Expression::Node) : Nil
      end

      private def table_read(table : CQL::Table, condition : Expression::Condition?) : Nil
        if table.is_a?(CQL::DerivedTable)
          table.subquery.try { |subquery| statement(subquery) }
        else
          @reads << {table.table_name, condition}
        end
      end

      private def nested(node : Expression::And | Expression::Or) : Nil
        nested(node.left)
        nested(node.right)
      end

      private def nested(node : Expression::Not) : Nil
        nested(node.condition)
      end

      private def nested(node : Expression::InSelect) : Nil
        statement(node.query)
      end

      private def nested(node : Expression::Exists) : Nil
        statement(node.sub_query)
      end

      private def nested(node : Expression::Condition) : Nil
      end
    end
  end
end
