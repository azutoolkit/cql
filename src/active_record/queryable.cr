require "../query"
require "json"
require "digest/md5"
require "./query_builder_sql_methods"
require "./query_builder"
require "./where_chain"
require "./finder_methods"
require "./calculations"
require "./relation_sql"
require "./default_scope"

module CQL
  module ActiveRecord
    # Marks a model's `self.query` as CQL's own, whose SQL is the same on every call (the plain
    # table query, or SoftDeletable's `deleted_at IS NULL`). A model that overrides `self.query`
    # loses the mark, so statements built from it are rendered per call.
    annotation StaticQuery
    end

    # The Queryable module provides Active Record-style chainable query methods
    # that integrate with the CQL::Query system. It implements the Active Record
    # query interface while maintaining type safety and performance.
    #
    # ## Features
    #
    # - Type-safe query building with compile-time checks
    # - Chainable query methods that return QueryBuilder instances
    # - Integration with existing CQL::Query functionality
    # - Support for eager loading and relationship queries
    # - Query caching and optimization
    # - Lazy evaluation for better performance
    #
    # ## Examples
    #
    # ```
    # # Basic queries
    # User.where(active: true).all
    # User.select(:name, :email).where(age: 18).all
    # User.order(:created_at).limit(10).all
    #
    # # Joins through associations
    # User.query.joins(:posts) { posts.published == true }.all
    #
    # # Aggregations
    # User.count
    # User.where(active: true).count
    #
    # # Method chaining
    # User.where(active: true)
    #   .order(:created_at)
    #   .limit(20)
    #   .offset(10)
    #   .all
    # ```
    module Queryable
      macro included
        # Create a new query builder for this model
        # - **@return** [QueryBuilder(T)] A new query builder instance
        #
        # **Example**
        # ```
        # User.query.where(active: true)
        # ```
        @[CQL::ActiveRecord::StaticQuery]
        def self.query
          default_scoped(QueryBuilder(self).from_model(self))
        end

        # Every row, without the model's `default_scope` or the soft-delete filter: `User.unscoped.where(...)`.
        def self.unscoped
          QueryBuilder(self).from_model(self)
        end

        # *relation* with the model's default scopes applied; each `default_scope` wraps this method.
        def self.default_scoped(relation)
          relation
        end

        # Conditions, an order or anything else every query of the model starts with, `find` included:
        #
        # ```
        # class Post
        #   include CQL::ActiveRecord::Model(Int64)
        #   default_scope { where(published: true).order_by(created_at: :desc) }
        # end
        #
        # Post.where(author_id: 1) # ... WHERE posts.published = ? AND posts.author_id = ? ORDER BY ...
        # Post.unscoped.count      # every row
        # ```
        #
        # The block runs on the relation, as a scope's does, each time a query starts, so it may read the time
        # or the request. Several `default_scope`s apply in the order they are declared, on the
        # model class (a subclass cannot declare one). Reading a record back by its key (`create!`, `reload!`), uniqueness checks and dependent
        # deletes do not apply it (see `DefaultScope`).
        macro default_scope(&block)
          \{% raise "default_scope needs a block: `default_scope { where(active: true) }`" unless block %}
          \{% unless @type.class.methods.any? { |method| method.name == "default_scoped" } %}
            \{% raise "default_scope: declare it on #{@type.superclass}, the model class; #{@type} is a subclass of it" %}
          \{% end %}
          def self.default_scoped(relation)
            scoped = previous_def
            return scoped if CQL::ActiveRecord::DefaultScope.skipped?
            CQL::ActiveRecord::Scopes.evaluate("default_scope", scoped) do
              \{{block.body}}
            end
          end

          # Marks the model's queries as built per call (see `static_query?`).
          def self.cql_default_scope? : Bool
            true
          end
        end

        # Create a QueryBuilder and execute select on it
        # - **@param** columns [Symbol*] The columns to select
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.select(*columns : Symbol | String)
          query.select(*columns)
        end

        # Select only these columns; the result rows are `Model::Row` records whose unselected columns are nil.
        # - **@param** columns [Symbol*] The columns to select
        # - **@return** [PartialBuilder(T, T::Row)] The query builder for the partial rows
        def self.select(*columns : Symbol)
          query.select(*columns)
        end

        # Create a QueryBuilder and execute select with hash syntax
        # - **@param** fields [Hash] The fields to select using hash syntax
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.select(**fields)
          query.select(**fields)
        end

        # `where.not(...)`, `where.missing(:assoc)`, `where.associated(:assoc)`.
        def self.where
          query.where
        end

        # The model's query with the conditions on the named columns replaced, its `default_scope`'s included.
        def self.rewhere(**fields)
          query.rewhere(**fields)
        end

        # :ditto:
        def self.rewhere(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any)))
          query.rewhere(conditions)
        end

        # The model's query reading only *columns*, whatever its `default_scope` selects.
        def self.reselect(*columns : Symbol)
          query.reselect(*columns)
        end

        # The model's query grouped by *columns*, whatever its `default_scope` groups by.
        def self.regroup(*columns : Symbol | String)
          query.regroup(*columns)
        end

        # The model's query keeping only the named parts of its `default_scope`: `Post.only(:where)`.
        def self.only(*parts : Symbol)
          query.only(*parts)
        end

        # The model's query with its rows locked (see `QueryBuilder#lock`): `Job.lock(skip_locked: true)`.
        def self.lock(mode : Symbol = :update, skip_locked : Bool = false, nowait : Bool = false) : QueryBuilder(self)
          query.lock(mode, skip_locked, nowait)
        end

        # :ditto:
        def self.lock(enabled : Bool) : QueryBuilder(self)
          query.lock(enabled)
        end

        # The model's query reading from a subquery (see `QueryBuilder#from`).
        def self.from(source) : QueryBuilder(self)
          query.from(source)
        end

        # The model's query with a common table expression (see `QueryBuilder#with`).
        def self.with(name : Symbol, source) : QueryBuilder(self)
          query.with(name, source)
        end

        # The model's query tagged with SQL comments (see `QueryBuilder#annotate`).
        def self.annotate(*comments : String) : QueryBuilder(self)
          query.annotate(*comments)
        end

        # The model's query with optimizer hints (see `QueryBuilder#optimizer_hints`).
        def self.optimizer_hints(*hints : String) : QueryBuilder(self)
          query.optimizer_hints(*hints)
        end

        # The cache key of the model's query (see `QueryBuilder#cache_key`).
        def self.cache_key : String
          query.cache_key
        end

        # The cache version of the model's rows (see `QueryBuilder#cache_version`).
        def self.cache_version : String
          query.cache_version
        end

        # :ditto:
        def self.cache_key_with_version : String
          query.cache_key_with_version
        end

        # The plan of the model's query (see `QueryBuilder#explain`).
        def self.explain(analyze : Bool = false) : String
          query.explain(analyze)
        end

        # The aggregate named by *operation* over the model's query (see `QueryBuilder#calculate`).
        def self.calculate(operation : Symbol, column : Symbol = :*)
          query.calculate(operation, column)
        end

        # A record of the model's query, with no order added (see `QueryBuilder#take`).
        def self.take
          query.take
        end

        # :ditto:
        def self.take(n : Int)
          query.take(n)
        end

        # :ditto:
        def self.take!
          query.take!
        end

        # The one record of the model's query (see `QueryBuilder#sole`).
        def self.sole
          query.sole
        end

        # The one record matching *fields* (see `QueryBuilder#find_sole_by`).
        def self.find_sole_by(**fields)
          query.find_sole_by(**fields)
        end

        # :ditto:
        def self.find_sole_by(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any)))
          query.find_sole_by(conditions)
        end

        # The model's query with attributes for the records it builds or creates (see `QueryBuilder#create_with`).
        def self.create_with(**attributes)
          query.create_with(**attributes)
        end

        # :ditto:
        def self.create_with(attributes : Hash(Symbol, DB::Any) | Nil)
          query.create_with(attributes)
        end

        # The first record, or a new unsaved one (see `QueryBuilder#first_or_initialize`).
        def self.first_or_initialize(**fields)
          query.first_or_initialize(**fields)
        end

        # :ditto:
        def self.first_or_initialize(**fields, & : self ->)
          query.first_or_initialize(**fields) { |record| yield record }
        end

        # The first record, or a new one saved with `save` (see `QueryBuilder#first_or_create`).
        def self.first_or_create(**fields)
          query.first_or_create(**fields)
        end

        # :ditto:
        def self.first_or_create(**fields, & : self ->)
          query.first_or_create(**fields) { |record| yield record }
        end

        # The first record, or a new one saved with `save!` (see `QueryBuilder#first_or_create!`).
        def self.first_or_create!(**fields)
          query.first_or_create!(**fields)
        end

        # :ditto:
        def self.first_or_create!(**fields, & : self ->)
          query.first_or_create!(**fields) { |record| yield record }
        end

        # The first record matching *fields*, or a new unsaved one (see `QueryBuilder#find_or_initialize_by`).
        def self.find_or_initialize_by(**fields)
          query.find_or_initialize_by(**fields)
        end

        # A record created from *fields*, or the existing one a unique constraint points to (see
        # `QueryBuilder#create_or_find_by`).
        def self.create_or_find_by(**fields)
          query.create_or_find_by(**fields)
        end

        # The model's query ordered by the position of *column*'s value in *values* (see `QueryBuilder#in_order_of`).
        def self.in_order_of(column : Symbol | String, values : Array, filter : Bool = true)
          query.in_order_of(column, values, filter)
        end

        # The model's query, its records read-only: `Post.readonly.where(...)`.
        def self.readonly(value : Bool = true)
          query.readonly(value)
        end

        # The model's query, its records strict (see `QueryBuilder#strict_loading`): `Post.strict_loading.all`.
        def self.strict_loading(value : Bool = true)
          query.strict_loading(value)
        end

        # Create a QueryBuilder and execute where on it
        # - **@param** conditions [Hash] The conditions to filter by
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.where(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any)))
          query.where(conditions)
        end

        # A raw SQL fragment with bound `?` / `:name` values (`sql` must be a literal).
        def self.where(__sql sql : String, *positional, **named)
          query.where(sql, *positional, **named)
        end

        # Create a QueryBuilder and execute where with hash syntax
        # - **@param** fields [Hash] The conditions using hash syntax
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.where(**fields)
          query.where(**fields)
        end

        # Create a QueryBuilder and execute where with block
        # - **@yield** [FilterBuilder] The block to build conditions
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.where(&)
          query.where { |columns| with columns yield columns }
        end

        @[Deprecated("Use `where { name.like(\"%a%\") }`")]
        def self.where_like(field : Symbol | String, pattern : String)
          query.where_like(field, pattern)
        end

        # Rows whose primary key is *key*, or any of *keys* (none for an empty array).
        def self.where_primary_key(key)
          query.where_primary_key(key)
        end

        # Order by typed columns: `User.order_by(created_at: :desc)`. An unknown column does not compile.
        def self.order_by(**fields)
          query.order_by(**fields)
        end

        # The name a class-level call hands its relation, already checked against `Association` when a literal: a
        # relation of a model with subclasses cannot take the enum (Crystal finds no `T::Association` through a
        # class that has subclasses), so it gets the text.
        protected def self.cql_association_text(name : Association) : String
          cql_association_name(name).to_s
        end

        # :ditto:
        protected def self.cql_association_text(name : String) : String
          name
        end

        # Joins associations declared on the model, and associations of associations; a block adds typed conditions
        # to the join. Names are checked as `QueryBuilder#joins` checks them: literals when the program compiles.
        def self.joins(**nested)
          query.joins(**nested)
        end

        # :ditto:
        def self.left_joins(**nested)
          query.left_joins(**nested)
        end

        {% for kind in %w[Association String] %}
          # :ditto:
          def self.joins(association : {{ kind.id }}, &)
            query.joins(cql_association_text(association)) { |columns| with columns yield columns }
          end

          # :ditto:
          def self.left_joins(association : {{ kind.id }}, &)
            query.left_joins(cql_association_text(association)) { |columns| with columns yield columns }
          end

          # :ditto:
          def self.joins(association : {{ kind.id }}, **nested)
            query.joins(cql_association_text(association), **nested)
          end

          # :ditto:
          def self.joins(association : {{ kind.id }}, *associations : {{ kind.id }}, **nested)
            query.joins(cql_association_text(association), *associations.map { |name| cql_association_text(name) }, **nested)
          end

          # :ditto:
          def self.left_joins(association : {{ kind.id }}, **nested)
            query.left_joins(cql_association_text(association), **nested)
          end

          # :ditto:
          def self.left_joins(association : {{ kind.id }}, *associations : {{ kind.id }}, **nested)
            query.left_joins(cql_association_text(association), *associations.map { |name| cql_association_text(name) }, **nested)
          end
        {% end %}

        # Create a QueryBuilder and execute order on it
        # - **@param** fields [Symbol*] The fields to order by
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.order(*fields : Symbol | String)
          query.order(*fields)
        end

        # Create a QueryBuilder and execute order with hash syntax
        # - **@param** fields [Hash] The fields and directions to order by
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.order(**fields)
          query.order(**fields)
        end

        # Create a QueryBuilder and execute limit on it
        # - **@param** value [Int32] The limit value
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.limit(value : Int32)
          query.limit(value)
        end

        # Create a QueryBuilder and execute offset on it
        # - **@param** value [Int32] The offset value
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.offset(value : Int32)
          query.offset(value)
        end

        # Create a QueryBuilder and execute group on it
        # - **@param** columns [Symbol*] The columns to group by
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.group(*columns : Symbol | String)
          query.group(*columns)
        end

        # Alias of `group`.
        @[Deprecated("Use `group`")]
        def self.group_by(*columns : Symbol | String)
          query.group(*columns)
        end

        # Create a QueryBuilder and execute having on it
        # - **@yield** [HavingBuilder] The block to build having conditions
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.having(&)
          query.having { |builder| with builder yield builder }
        end

        # Create a QueryBuilder and execute distinct on it
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.distinct
          query.distinct
        end

        # Create a QueryBuilder with associations to preload (eager load).
        # Preloading fetches associated records in batch queries to avoid N+1 queries.
        # A literal name is checked when the program compiles, a String when the call runs.
        # - **@return** [QueryBuilder(T)] The query builder instance with preload configured
        #
        # **Example**
        # ```
        # User.preload(:posts).all                     # Preload an association
        # User.where(active: true).preload(:posts).all # Chain with where
        # ```
        def self.preload(**nested)
          query.preload(**nested)
        end

        {% for kind in %w[Association String] %}
          # :ditto:
          def self.preload(association : {{ kind.id }}, **nested)
            query.preload(cql_association_text(association), **nested)
          end

          # :ditto:
          def self.preload(association : {{ kind.id }}, *associations : {{ kind.id }}, **nested)
            query.preload(cql_association_text(association), *associations.map { |name| cql_association_text(name) }, **nested)
          end
        {% end %}

        {% for kind in %w[Association String] %}
          # Reads the associations with the records, in one query that joins them: see `QueryBuilder#eager_load`.
          def self.eager_load(association : {{ kind.id }})
            query.eager_load(cql_association_text(association))
          end

          # :ditto:
          def self.eager_load(association : {{ kind.id }}, *associations : {{ kind.id }})
            query.eager_load(cql_association_text(association), *associations.map { |name| cql_association_text(name) })
          end
        {% end %}

        # Execute automatic inner join
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.join(table_or_alias : Symbol)
          query.join(table_or_alias)
        end

        # Execute automatic left join
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.left(table_or_alias : Symbol)
          query.left(table_or_alias)
        end

        # Execute automatic right join
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.right(table_or_alias : Symbol)
          query.right(table_or_alias)
        end

        # Execute inner join with block conditions
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@yield** [FilterBuilder] The block to build join conditions
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.join(table_or_alias : Symbol, &block : Expression::FilterBuilder -> Expression::ConditionBuilder)
          query.join(table_or_alias, &block)
        end

        # Execute left join with block conditions
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@yield** [FilterBuilder] The block to build join conditions
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.left(table_or_alias : Symbol, &block : Expression::FilterBuilder -> Expression::ConditionBuilder)
          query.left(table_or_alias, &block)
        end

        # Execute right join with block conditions
        # - **@param** table_or_alias [Symbol | Hash] The table or alias mapping
        # - **@yield** [FilterBuilder] The block to build join conditions
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.right(table_or_alias : Symbol, &block : Expression::FilterBuilder -> Expression::ConditionBuilder)
          query.right(table_or_alias, &block)
        end

        # Execute automatic inner join using named arguments for table aliasing
        # - **@param** tables_with_aliases [NamedTuple] Table name => alias
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.join(**tables_with_aliases)
          query.join(**tables_with_aliases)
        end

        # Execute automatic left join using named arguments for table aliasing
        # - **@param** tables_with_aliases [NamedTuple] Table name => alias
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.left(**tables_with_aliases)
          query.left(**tables_with_aliases)
        end

        # Execute automatic right join using named arguments for table aliasing
        # - **@param** tables_with_aliases [NamedTuple] Table name => alias
        # - **@return** [QueryBuilder(T)] The query builder instance
        def self.right(**tables_with_aliases)
          query.right(**tables_with_aliases)
        end

        {% for name in %w[load_async count_async sum_async minimum_async maximum_async average_async pluck_async ids_async exists_async] %}
          # The relation's `{{name.id}}`: see `QueryBuilder#{{name.id}}`.
          def self.{{name.id}}(*args, **options)
            query.{{name.id}}(*args, **options)
          end
        {% end %}

        # :ditto:
        def self.pluck_async(&)
          query.pluck_async { |columns| with columns yield columns }
        end

        # Execute count aggregate
        # - **@param** column [Symbol] The column to count (defaults to *)
        # - **@return** [Int64] The count result
        def self.count(column : Symbol = :*)
          result = query.count(column)
          result = result.get(Int64 | Int32 | Nil) if result.responds_to?(:get)
          result || 0
        end

        {% for aggregate in %w[sum avg min max] %}
          # The {{aggregate.id}} read as *kind*, nil when it is NULL (no rows): `{{aggregate.id}}(:price, as: BigDecimal)`
          # for a decimal column, whose aggregate does not fit the numbers the plain form reads.
          def self.{{aggregate.id}}(column : Symbol, as kind : U.class) : U? forall U
            query.{{aggregate.id}}(column, as: kind)
          end
        {% end %}

        # Execute sum aggregate
        # - **@param** column [Symbol] The column to sum
        # - **@return** [Float64 | Int64] The sum result
        def self.sum(column : Symbol)
          result = query.sum(column)
          result = result.get(Int64 | Float64 | Int32 | Nil) if result.responds_to?(:get)
          result || 0
        end

        # Execute avg aggregate
        # - **@param** column [Symbol] The column to average
        # - **@return** [Float64] The average result
        def self.avg(column : Symbol)
          result = query.avg(column)
          result = result.get(Float64 | Int64 | Int32 | Nil) if result.responds_to?(:get)
          result || 0.0
        end

        # Execute min aggregate
        # - **@param** column [Symbol] The column to find minimum
        # - **@return** [DB::Any] The minimum result
        def self.min(column : Symbol)
          result = query.min(column)
          result = result.get(Int64 | Float64 | Int32 | Nil) if result.responds_to?(:get)
          result || 0
        end

        # Execute max aggregate
        # - **@param** column [Symbol] The column to find maximum
        # - **@return** [DB::Any] The maximum result
        def self.max(column : Symbol)
          result = query.max(column)
          result = result.get(Int64 | Float64 | Int32 | Nil) if result.responds_to?(:get)
          result || 0
        end

        # Find all records matching the current query
        # - **@return** [Array(T)] Array of model instances
        def self.all
          query.all
        end

        # Find first record matching the current query
        # - **@return** [T?] First model instance or nil
        def self.first
          query.first
        end

        # The first record or nil: `User.first?` (same as `first`).
        def self.first?
          query.first?
        end

        # Find first record matching the current query, raises if not found
        # - **@return** [T] First model instance
        def self.first!
          query.first!
        end

        # Find last record matching the current query
        # - **@return** [T?] Last model instance or nil
        def self.last
          query.last
        end

        # The first *n* records (see `QueryBuilder#first(n)`).
        def self.first(n : Int) : Array(self)
          query.first(n)
        end

        # The last *n* records (see `QueryBuilder#last(n)`).
        def self.last(n : Int) : Array(self)
          query.last(n)
        end

        # Find last record matching the current query, raises if not found
        # - **@return** [T] Last model instance
        def self.last!
          query.last!
        end

        # Iterate over each record matching the current query
        # - **@yield** [T] Each model instance
        def self.each(& : self ->)
          query.each { |record| yield record }
        end

        # Check if any records exist matching the current query
        # - **@return** [Bool] True if records exist
        def self.exists? : Bool
          query.exists?
        end

        # Check if no records exist matching the current query
        # - **@return** [Bool] True if no records exist
        def self.empty?
          !exists?
        end

        # Find record by primary key
        # - **@param** id [Int32 | Int64 | UUID | String] The primary key value
        # - **@return** [T?] The record or nil if not found
        def self.find(id)
          find?(id)
        end

        # The records with these primary keys, in the order given (see `QueryBuilder#find(keys)`).
        def self.find(keys : Array) : Array(self)
          query.find(keys)
        end

        # :ditto:
        def self.find(first, second, *rest) : Array(self)
          query.find(first, second, *rest)
        end

        # As `find(keys)`, raising `DB::NoResultsError` naming the keys that have no record.
        def self.find!(keys : Array) : Array(self)
          query.find!(keys)
        end

        # :ditto:
        def self.find!(first, second, *rest) : Array(self)
          query.find!(first, second, *rest)
        end

        def self.find?(id)
          {% if Pk == UUID %}
            key = id.to_s
          {% else %}
            key = id
          {% end %}
          # A single-table inheritance model reads each row's class first, which the cached statement does not
          return find_statement.bind(key).get(self) if static_query? && inheritance_column.nil? && key.is_a?(DB::Any)
          query.where_primary_key(key).first
        end

        # :nodoc:
        # Whether the model reads through CQL's own `self.query` (see `StaticQuery`). `@type` is the
        # receiver, so a subclass, or a model that defines its own `self.query`, answers false.
        def self.static_query? : Bool
          \{% begin %}
            \{% scope = @type.class.methods.find { |method| method.name == "query" && method.args.empty? } %}
            \{% default_scoped = @type.class.methods.any? { |method| method.name == "cql_default_scope?" } %}
            \{% if scope && scope.annotation(CQL::ActiveRecord::StaticQuery) && !default_scoped %} true \{% else %} false \{% end %}
          \{% end %}
        end

        # The query's SQL does not change between calls (see `StaticQuery`), so it is rendered once
        # per model and schema/table, and only the id is rebound.
        @@find_statement : CQL::StatementTemplate? = nil

        private def self.find_statement : CQL::StatementTemplate
          cached = @@find_statement
          return cached if cached && cached.renders?(schema, table)
          @@find_statement = render_find_statement
        end

        # The id is the last WHERE value, bound just before the LIMIT.
        private def self.render_find_statement : CQL::StatementTemplate
          sentinel = {% if Pk == Int32 || Pk == Int64 %}0{% else %}""{% end %}
          sql, params = query.where_primary_key(sentinel).query.limit(1).to_sql
          CQL::StatementTemplate.new(schema, table, sql, params, value_index: params.size - 2)
        end

        # Find record by primary key, raises if not found
        # - **@param** id [Int32 | Int64 | UUID | String] The primary key value
        # - **@return** [T] The record
        def self.find!(id)
          result = find(id)
          raise DB::NoResultsError.new("No records found with #{primary_key_columns.join(", ")}=#{id}") unless result
          result
        end

        # Find record by attributes
        # - **@param** conditions [Hash] The conditions to search by
        # - **@return** [T?] The first matching record or nil
        def self.find_by(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any)))
          query.where(conditions).first
        end

        # Find record by attributes with hash syntax
        # - **@param** fields [Hash] The conditions using hash syntax
        # - **@return** [T?] The first matching record or nil
        def self.find_by(**fields)
          query.where(**fields).first
        end

        # Find record by attributes, raises if not found
        # - **@param** conditions [Hash] The conditions to search by
        # - **@return** [T] The first matching record
        def self.find_by!(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any)))
          result = find_by(conditions)
          raise DB::NoResultsError.new("No records found with conditions: #{conditions}") unless result
          result
        end

        # Find record by attributes, raises if not found (hash syntax)
        # - **@param** fields [Hash] The conditions using hash syntax
        # - **@return** [T] The first matching record
        def self.find_by!(**fields)
          result = find_by(**fields)
          raise DB::NoResultsError.new("No records found with conditions: #{fields}") unless result
          result
        end

        # Check if records exist with given conditions
        # - **@param** conditions [Hash] The conditions to check
        # - **@return** [Bool] True if records exist
        def self.exists?(conditions : Hash(String | Symbol, DB::Any | Array(DB::Any)))
          query.where(conditions).exists?
        end

        # Check if records exist with given conditions (hash syntax)
        # - **@param** fields [Hash] The conditions using hash syntax
        # - **@return** [Bool] True if records exist
        def self.exists?(**fields)
          query.where(**fields).exists?
        end

        # Batch processing - iterate over records in batches
        # - **@param** batch_size [Int32] Size of each batch
        # - **@yield** [T] Each record
        def self.find_each(batch_size : Int32 = 1000, &block : self ->)
          query.find_each(batch_size, &block)
        end

        # Process records in batches
        # - **@param** batch_size [Int32] Size of each batch
        # - **@yield** [Array(T)] Each batch of records
        def self.find_in_batches(batch_size : Int32 = 1000, &block : Array(self) ->)
          query.find_in_batches(batch_size, &block)
        end

        # Extract column values from all matching records
        # - **@param** columns [Symbol*] The columns to extract
        # - **@return** [Array] Array of values or arrays if multiple columns
        def self.pluck(*columns : Symbol, as as_kind = DB::Any)
          query.pluck(*columns, as: as_kind)
        end

        # Extract a single column value from the first matching record
        # - **@param** column [Symbol] The column to extract
        # - **@return** [DB::Any?] The value or nil if no records
        def self.pick(column : Symbol, as as_kind = DB::Any)
          query.pick(column, as: as_kind)
        end

        # Typed `pluck { name }` / `pluck { {id, name} }` over every row (see `QueryBuilder#pluck(&)`).
        def self.pluck(&)
          query.pluck { |columns| with columns yield columns }
        end

        # Typed `pick { {id, name} }`: the first row's columns, or nil.
        def self.pick(&)
          query.pick { |columns| with columns yield columns }
        end

        # Get array of primary key values
        # - **@return** [Array] Array of primary key values
        def self.ids(as as_kind = Int64)
          query.ids(as: as_kind)
        end

        # Get maximum value of a column
        # - **@param** column [Symbol] The column to find maximum
        # - **@return** [DB::Any?] The maximum value or nil
        def self.maximum(column : Symbol)
          query.max(column)
        end

        # Get minimum value of a column
        # - **@param** column [Symbol] The column to find minimum
        # - **@return** [DB::Any?] The minimum value or nil
        def self.minimum(column : Symbol)
          query.min(column)
        end

        # Get average value of a column
        # - **@param** column [Symbol] The column to average
        # - **@return** [Float64?] The average value or nil
        def self.average(column : Symbol)
          query.avg(column)
        end

        # The distinct values of *column*: `User.distinct_values(:role, as: String)`.
        def self.distinct_values(column : Symbol, as as_kind = DB::Any)
          query.distinct_values(column, as: as_kind)
        end

        @[Deprecated("Use `distinct_values`")]
        def self.distinct(column : Symbol, as as_kind = DB::Any)
          distinct_values(column, as: as_kind)
        end

        # Delete all records matching current scope
        # - **@return** [Int64] Number of deleted records
        def self.delete_all
          # Use CQL::Delete to delete all records matching the query
          delete_query = CQL::Delete
            .new({{@type.id}}.schema)
            .from({{@type.id}}.table)
          # Add where condition if it exists
          if where_condition = query.query.where
            delete_query.where(where_condition)
          end

          result = delete_query.commit
          result.rows_affected
        end

        # Replace existing order clause
        # - **@param** fields [Symbol*] The fields to order by
        # - **@return** [QueryBuilder(T)] A new query builder instance
        def self.reorder(*fields : Symbol | String)
          query.reorder(*fields)
        end

        # Replace existing order clause with hash syntax
        # - **@param** fields [Hash] The fields and directions to order by
        # - **@return** [QueryBuilder(T)] A new query builder instance
        def self.reorder(**fields)
          query.reorder(**fields)
        end

        # Reverse the order of the query
        # - **@return** [QueryBuilder(T)] A new query builder instance
        def self.reverse_order
          query.reverse_order
        end

        # Remove specific scopes from the query
        # - **@param** scopes [Symbol*] The scopes to remove
        # - **@return** [QueryBuilder(T)] A new query builder instance
        def self.unscope(*scopes : Symbol)
          query.unscope(*scopes)
        end



        # Return a QueryBuilder that will return no results
        # - **@return** [QueryBuilder(T)] A query builder that returns no results
        def self.none
          query.none
        end

        # Check if any records exist
        # - **@return** [Bool] True if any records exist
        def self.any?
          query.any?
        end

        # Check if many records exist (more than one)
        # - **@return** [Bool] True if more than one record exists
        def self.many?
          query.many?
        end

        # Get the count of records
        # - **@return** [Int64] The number of records
        def self.size
          query.size
        end
      end
    end
  end
end
