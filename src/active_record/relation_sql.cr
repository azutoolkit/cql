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
