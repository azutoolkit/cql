module CQL
  module ActiveRecord
    module Queryable
      # Relation forms of `CQL::Query`'s row locks, subquery sources, common table expressions, SQL comments,
      # optimizer hints and `explain`.
      class QueryBuilder(T)
        # Locks the rows the relation reads until the transaction ends: `FOR UPDATE` (or `:share` for `FOR SHARE`),
        # optionally `SKIP LOCKED` or `NOWAIT`. PostgreSQL, CockroachDB and MySQL; SQLite raises when SQL is built.
        #
        # ```
        # Job.where(state: "ready").order_by(id: :asc).limit(10).lock(skip_locked: true).to_a
        # ```
        def lock(mode : Symbol = :update, skip_locked : Bool = false, nowait : Bool = false) : self
          clone_builder.tap(&.query.lock(mode, skip_locked, nowait))
        end

        # `lock(true)` is `lock`; `lock(false)` drops a lock the relation (or its `default_scope`) holds.
        def lock(enabled : Bool) : self
          return lock if enabled
          clone_builder.tap(&.query.unscope(:lock))
        end

        # Reads the records from *source* instead of the model's table: `FROM (subquery) AS <the model's table>`,
        # so the relation's columns, conditions and order resolve against it. The subquery must select the model's
        # columns. Call it before `joins` and `select`: it replaces the FROM clause and the select list, and a join
        # already on the relation raises.
        #
        # ```
        # recent = Post.order_by(id: :desc).limit(100)
        # Post.from(recent).where(published: true).count
        # ```
        def from(source : QueryBuilder) : self
          from(source.source_query)
        end

        # :ditto:
        def from(source : CQL::Executable) : self
          if @query.joins?
            raise ArgumentError.new("from replaces the relation's FROM clause and would drop its joins: call from before joins")
          end
          clone_builder.tap(&.query.from(source, as: T.table))
        end

        # Declares `WITH name AS (source)`, which the relation's conditions and joins can then read like a table
        # (`where("posts.author_id IN (SELECT id FROM active_authors)")`).
        def with(name : Symbol, source : QueryBuilder) : self
          self.with(name, source.source_query)
        end

        # :ditto:
        def with(name : Symbol, source : CQL::Executable) : self
          clone_builder.tap(&.query.with(name, source))
        end

        # Appends `/* comment */` to the relation's statements (its reads, counts and aggregates), to find them in
        # the database's logs: `Post.where(published: true).annotate("feed")`.
        def annotate(*comments : String) : self
          clone_builder.tap(&.query.annotate(*comments))
        end

        # Optimizer hints after `SELECT` (MySQL; other databases see a comment):
        # `Post.optimizer_hints("MAX_EXECUTION_TIME(1000)")`.
        def optimizer_hints(*hints : String) : self
          clone_builder.tap(&.query.optimizer_hints(*hints))
        end

        # A key naming the relation's query for a cache: `"<schema>/<table>/query-<MD5 of its SQL and parameters>"`.
        # A lock, comments and hints do not change it (they do not change which rows are read). It does not change
        # when the rows do; pair it with `cache_version` (or use `cache_key_with_version`).
        def cache_key : String
          # `inspect` keeps a Time's sub-second digits, which `to_s` drops
          sql, params = @query.clone.unscope(:lock, :annotate, :optimizer_hints).tap { |query| key_columns(query) }.to_sql
          "#{@query.schema.name}/#{T.table}/query-#{Digest::MD5.hexdigest("#{sql}\n#{params.inspect}")}"
        end

        # What the relation's records look like now, read in one query: `"<count>-<latest updated_at>"`
        # (`"3-20261215101500123456"`), or `"<count>"` when the table has no `updated_at` column. It counts the
        # model's records (a join counts each record once, a select list is ignored) and changes when one is added,
        # removed or has its `updated_at` moved. A change that leaves `updated_at` alone is not seen, and the
        # timestamp has the column's precision.
        def cache_version : String
          count, latest = read_cache_version
          latest ? "#{count}-#{latest.to_utc.to_s("%Y%m%d%H%M%S%6N")}" : count.to_s
        end

        # `"#{cache_key}-#{cache_version}"`.
        def cache_key_with_version : String
          "#{cache_key}-#{cache_version}"
        end

        # The columns `all` reads, so a `select` that returns other rows gives another key.
        private def key_columns(query : CQL::Query) : Nil
          return if !query.columns.empty? || query.select_expressions?
          query.columns.concat(@query.schema.fetch_table(T.table, model: T.name).columns.values)
        end

        private def read_cache_version : {Int64, Time?}
          stamped = @query.schema.fetch_table(T.table, model: T.name).columns.has_key?(:updated_at)
          versioned = cache_version_query(stamped)
          row = versioned.get(as: {Int64 | Int32, Time?}) || {0_i64, nil}
          {row[0].to_i64, row[1]}
        end

        # The number and the latest `updated_at` of the relation's records: the relation (its joins, order and window
        # as they are) reduced to the model's primary key and `updated_at`, read as a subquery whose distinct keys are
        # counted, so a record a join repeats counts once. DISTINCT with a window decides rows by a select list the
        # version does not read, so it raises, as a grouping does.
        private def cache_version_query(stamped : Bool) : CQL::Query
          rows = aggregate_query
          raise ArgumentError.new("cache_version on #{T.name}: a composite primary key has no one column to count") if T.composite_primary_key?
          raise ArgumentError.new("cache_version on a grouped relation: its rows are groups, not records") if rows.group_by?
          windowed = rows.limit || rows.offset
          if windowed && (rows.distinct? || rows.distinct_on?)
            raise ArgumentError.new("cache_version on a DISTINCT relation with limit or offset: the window is decided by a select list the version does not read")
          end
          rows.unscope(:order) unless windowed
          rows.unscope(:select, :distinct)
          rows.columns << T.cql_column(T.primary_key_column)
          rows.columns << T.cql_column(:updated_at) if stamped
          versioned = CQL::Query.new(rows.schema)
          comments_to_outer(rows, versioned)
          versioned.from(rows, as: :versioned_rows)
          versioned.count(T.cql_column(T.primary_key_column).name, distinct: true) # versioned_rows is the only table
          versioned.max(:updated_at) if stamped
          versioned.using(rows.executor)
        end

        # :nodoc:
        # The query `all` runs (the model's own columns when joined), for use as another query's source.
        def source_query : CQL::Query
          query = row_query(T)
          query.same?(@query) ? query.clone : query
        end

        # The database's plan for the query `all` runs, one line per plan row; `analyze: true` runs and times it.
        def explain(analyze : Bool = false) : String
          row_query(T).explain(analyze)
        end
      end
    end
  end
end
