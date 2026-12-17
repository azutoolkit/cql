module CQL
  # The MergeQuery class is responsible for merging the properties of one Query object
  # into another. It encapsulates the logic previously found in Query#merge.
  class MergeQuery
    @current_query : Query
    @other_query : Query

    # Initializes a new MergeQuery instance.
    # - @param current_query The query to be modified.
    # - @param other_query The query whose properties will be merged into current_query.
    def initialize(@current_query : Query, @other_query : Query)
    end

    # The other query's `create_with` attributes win over the current one's.
    private def merge_create_with : Nil
      theirs = @other_query.create_with
      return unless theirs
      @current_query.create_with = (@current_query.create_with || {} of Symbol => DB::Any).merge(theirs)
    end

    # Executes the merge operation, modifying `@current_query` in place.
    # - @return The modified `@current_query` object.
    def execute : Query
      # Schema check remains at the beginning
      unless @current_query.schema.object_id == @other_query.schema.object_id
        raise ArgumentError.new "Cannot merge queries: Schemas are different."
      end

      merge_distinct
      merge_locking
      @current_query.readonly = @current_query.readonly? || @other_query.readonly?
      @current_query.strict_loading = Query.combined_strict_loading(@current_query.strict_loading, @other_query.strict_loading)
      @other_query.eager_loads.each { |name| @current_query.eager_loads << name unless @current_query.eager_loads.includes?(name) }
      merge_create_with
      merge_ctes
      merge_collections
      merge_query_tables
      merge_where_clause
      merge_group_by
      merge_having_clause
      merge_order_by
      merge_limit
      merge_offset

      @current_query
    end

    # A lock is a safety guarantee: a locked scope merged into another stays locked.
    private def merge_locking
      @current_query.row_lock = @other_query.row_lock || @current_query.row_lock
      @current_query.distinct_on.concat(@other_query.distinct_on).uniq!(&.object_id) if @other_query.distinct_on?
    end

    private def merge_distinct
      # Uses the 'distinct=' setter on Query (to be added via 'property' macro)
      @current_query.distinct = @current_query.distinct? || @other_query.distinct?
    end

    # CTEs travel with the query that uses them; the same name must mean the same CTE.
    private def merge_ctes
      if @other_query.ctes?
        @other_query.ctes.each do |cte|
          existing = @current_query.ctes.find { |current| current.name == cte.name }
          raise ArgumentError.new("Merge conflict: CTE #{cte.name} is defined differently in both queries") if existing && existing.object_id != cte.object_id
          @current_query.ctes << cte unless existing
        end
      end
      @other_query.derived_tables.each { |name, table| @current_query.derived_tables[name] ||= table } if @other_query.derived_tables?
      @current_query.recursive = @current_query.recursive? || @other_query.recursive?
    end

    private def merge_collections
      # These directly modify collections obtained via getters. This is okay.
      @current_query.columns.concat(@other_query.columns).uniq!(&.object_id)
      @current_query.column_aliases.merge!(@other_query.column_aliases) if @other_query.column_aliases?
      @current_query.select_expressions.concat(@other_query.select_expressions).uniq!(&.object_id) if @other_query.select_expressions?
      merge_joins
      @current_query.annotation_texts.concat(@other_query.annotation_texts).uniq! if @other_query.annotation_texts?
      @current_query.optimizer_hint_texts.concat(@other_query.optimizer_hint_texts).uniq! if @other_query.optimizer_hint_texts?
    end

    # Joins concatenated, except one the other query made for an eager load of a table this query eager loads too:
    # the same association, joined once. Any other repeated table still fails as before.
    private def merge_joins : Nil
      return unless @other_query.joins?
      shared = @other_query.eager_tables & @current_query.eager_tables
      added = @other_query.joins.reject { |join| shared.includes?(join.table.alias_name || join.table.table.table_name.to_s) }
      @current_query.joins.concat(added).uniq!(&.object_id)
      @other_query.eager_tables.each { |table| @current_query.eager_tables << table unless @current_query.eager_tables.includes?(table) }
    end

    private def merge_query_tables
      # Modifies the hash obtained via getter. This is okay.
      @other_query.query_tables.each do |alias_str, other_info|
        if current_info = @current_query.query_tables[alias_str]?
          if current_info[:table].object_id != other_info[:table].object_id || current_info[:alias] != other_info[:alias]
            raise ArgumentError.new "Merge conflict: Alias '#{alias_str}' in merged query refers to a different table or internal alias string than in the current query. Current table: #{current_info[:table].table_name}, Other table: #{other_info[:table].table_name}"
          end
        else
          @current_query.query_tables[alias_str] = other_info
        end
      end
    end

    private def merge_where_clause
      current_w = @current_query.where
      other_w = @other_query.where

      if current_w
        if other_w
          # Assuming Expression::And and Expression::Where are available in this scope
          merged_condition = Expression::And.new(current_w.condition, other_w.condition)
          # Uses the 'where=' setter on Query (to be added via 'property' macro)
          @current_query.where = Expression::Where.new(merged_condition)
        end
      else
        # Uses the 'where=' setter on Query
        @current_query.where = other_w
      end
    end

    private def merge_group_by
      # Modifies the array obtained via getter. This is okay.
      @current_query.group_by.concat(@other_query.group_by).uniq!(&.object_id) if @other_query.group_by?
    end

    private def merge_having_clause
      current_h = @current_query.having
      other_h = @other_query.having

      if current_h
        if other_h
          # Assuming Expression::And and Expression::Having are available
          merged_condition = Expression::And.new(current_h.condition, other_h.condition)
          # Uses the 'having=' setter on Query (to be added via 'property' macro)
          @current_query.having = Expression::Having.new(merged_condition)
        end
      else
        # Uses the 'having=' setter on Query
        @current_query.having = other_h
      end
    end

    private def merge_order_by
      # Modifies the hash obtained via getter. This is okay.
      return unless @other_query.order_by?
      @other_query.order_by.each do |col, dir|
        @current_query.order_by[col] = dir
      end
    end

    private def merge_limit
      oq_limit = @other_query.limit
      if oq_limit
        cq_limit = @current_query.limit
        if cq_limit
          # Uses the 'limit=' setter on Query (to be added via 'property' macro)
          @current_query.limit = Math.min(cq_limit, oq_limit)
        else
          # Uses the 'limit=' setter on Query
          @current_query.limit = oq_limit
        end
      end
    end

    private def merge_offset
      # Uses the 'offset=' setter on Query (to be added via 'property' macro)
      if oq_offset = @other_query.offset
        @current_query.offset = oq_offset
      end
    end
  end
end
