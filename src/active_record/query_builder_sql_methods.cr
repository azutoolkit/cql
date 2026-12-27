module CQL
  module ActiveRecord
    module Queryable
      # The relation methods whose names `Enumerable` also has (`count`, `select`, `find`, `sum` ...), with their SQL
      # meaning. `QueryBuilder` and `PartialBuilder` include this module after `Enumerable`, so a call without a block
      # reaches these and a call with a block reaches `Enumerable`: an include made later wins over an earlier one,
      # and a subclass's own `include Enumerable` would otherwise hide the parent's methods.
      module SqlMethods(T)
        # Add columns to select
        # - **@param** columns [Symbol*] The columns to select
        # - **@return** [QueryBuilder(T)] Self for chaining
        def select(*columns : Symbol | String)
          clone_builder.tap(&.query.select(*columns))
        end

        # Select only these columns; the result rows (`to_a`, `first`, ...) are
        # `Model::Row` records whose unselected columns are nil.
        #
        # Returns a `PartialBuilder(T, T::Row)`. The row type is named from `T` by a macro: Crystal finds no `T::Row` through a model that has subclasses.
        def select(*columns : Symbol)
          query = @query.clone
          columns.each { |column| query.columns << T.cql_column(column) }
          {% begin %}
            PartialBuilder(T, {{ T }}::Row).new(query, @model_class, @preload_specs.dup)
          {% end %}
        end

        # Add columns to select with hash syntax
        # - **@param** fields [Hash] The fields to select using hash syntax
        # - **@return** [QueryBuilder(T)] Self for chaining
        def select(**fields)
          clone_builder.tap(&.query.select(**fields))
        end

        # Execute automatic inner join
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@return** [QueryBuilder(T)] Self for chaining
        def join(table_or_alias : Symbol)
          clone_builder.tap(&.query.join(table_or_alias))
        end

        # Execute inner join with block conditions
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@yield** [FilterBuilder] The block to build join conditions
        # - **@return** [QueryBuilder(T)] Self for chaining
        def join(table_or_alias : Symbol, &block : Expression::FilterBuilder -> Expression::ConditionBuilder)
          builder = clone_builder
          builder.query.join(table_or_alias, &block)
          builder
        end

        # Execute automatic inner join using named arguments for table aliasing
        # - **@param** tables_with_aliases [NamedTuple] Table name => alias
        # - **@return** [QueryBuilder(T)] Self for chaining
        def join(**tables_with_aliases)
          clone_builder.tap(&.query.join(**tables_with_aliases))
        end

        # Counts the rows the query returns, or the non-NULL values of *column*.
        # Without LIMIT or OFFSET, ORDER BY is dropped. With either it counts a derived
        # table (`SELECT COUNT(*) FROM (...) AS counted_rows`); ORDER BY stays inside it
        # when counting a column, since it decides which rows fall in the window, and
        # `group` counts the groups in the window.
        # `distinct` with joins plus LIMIT or OFFSET keeps every joined column inside
        # the derived table (MySQL rejects duplicate column names there), and unaliased
        # aggregate selects cannot be counted with LIMIT or OFFSET.
        # - **@param** column [Symbol] The column to count (defaults to *)
        # - **@return** [Int64] The count result
        def count(column : Symbol = :*)
          read_count(count_query(column))
        end

        # Add sum aggregate
        # - **@param** column [Symbol] The column to sum
        # - **@return** [Float64 | Int64] The sum result
        def sum(column : Symbol)
          result = aggregate_query.sum(column).plain_aggregates
          result = result.get(Int64 | Float64 | Int32 | Nil) if result.responds_to?(:get)
          result || 0_i64
        end

        # Add min aggregate
        # - **@param** column [Symbol] The column to find minimum
        # - **@return** [DB::Any] The minimum result
        def min(column : Symbol)
          result = aggregate_query.min(column)
          result = result.get(Int64 | Float64 | Int32 | Nil) if result.responds_to?(:get)
          result || 0
        end

        # Add max aggregate
        # - **@param** column [Symbol] The column to find maximum
        # - **@return** [DB::Any] The maximum result
        def max(column : Symbol)
          result = aggregate_query.max(column)
          result = result.get(Int64 | Float64 | Int32 | Nil) if result.responds_to?(:get)
          result || 0
        end

        # Check if no records exist
        # - **@return** [Bool] True if no records exist
        def empty?
          if records = memo
            return records.empty?
          end
          !exists?
        end

        # Find record by primary key
        # - **@param** id [Int32 | Int64] The primary key value
        # - **@return** [T?] The record or nil if not found
        def find(id)
          where_primary_key(id).first
        end

        # Find record by primary key, raises if not found
        # - **@param** id [Int32 | Int64] The primary key value
        # - **@return** [T] The record
        def find!(id)
          result = find(id)
          raise DB::NoResultsError.new("No records found with #{T.primary_key_columns.join(", ")}=#{id}") unless result
          result
        end

        # Alias of `group`.
        @[Deprecated("Use `group`")]
        def group_by(*columns : Symbol | String)
          group(*columns)
        end

        # Check if any records exist
        # - **@return** [Bool] True if any records exist
        def any?
          if records = memo
            return !records.empty?
          end
          exists?
        end

        # How many records: the loaded ones, else `count` (a `COUNT` query). `count` always queries.
        def size : Int64
          if records = memo
            return records.size.to_i64
          end
          count.to_i64
        end
      end
    end
  end
end
