require "./expressions"

module Expression
  class FilterBuilder
    @tables : Hash(String, Expression::Table) = {} of String => Expression::Table

    def initialize(query_tables : Hash(String, CQL::Query::QueryTableInfo))
      query_tables.each do |alias_str, table_info|
        @tables[alias_str] = Expression::Table.new(table_info[:table], alias_str)
      end
    end

    def exists?(sub_query : CQL::Query)
      ConditionBuilder.new(Exists.new(sub_query.build))
    end

    def not(condition : ConditionBuilder) : ConditionBuilder
      condition.not
    end

    def raw(sql : String, *positional, **named)
      CQL.raw(sql, *positional, **named)
    end

    # The filter block named a table the query does not read from.
    private def unknown_table(name : String) : ArgumentError
      ArgumentError.new("The query has no table or alias :#{CQL::UnknownName.shown(name)}.#{CQL::UnknownName.suggestion(name, @tables.keys)} " \
                        "It reads from: #{@tables.keys.join(", ")}. Add it with from or a join, or use one of these.")
    end

    # Direct table access method
    def table(name : String)
      @tables[name]? || raise unknown_table(name)
    end

    def table(name : Symbol)
      table(name.to_s)
    end

    # Generate methods for each table using method_missing
    macro method_missing(call)
      def {{call.name.id}}
        table_name = {{call.name.stringify}}
        table = @tables[table_name]?
        table || raise unknown_table(table_name)
      end
    end
  end
end
