module CQL
  # The changes to a database that are not changes to a table. A schema runs them as they are called
  # (`schema.create_view`); a migration's `change` also knows how to undo each one.
  module DatabaseObjects
    # Creates a view over *query*: SQL as a `String`, or a `CQL::Query` that binds no value (a view cannot
    # hold one). The SQL is trusted, like a check's condition: never build it from user input.
    # *or_replace* redefines an existing view, which no rollback can undo.
    #
    # ```
    # create_view :active_users, "SELECT id, name FROM users WHERE active"
    # ```
    def create_view(name : Symbol | String, query : String | Query, *, or_replace : Bool = false) : Nil
      database_change(Expression::CreateView.new(name.to_s, DatabaseObjects.view_query(name, query), or_replace: or_replace))
    end

    # Drops a view. Give it the view's *query* and a rollback creates the view again.
    def drop_view(name : Symbol | String, query : (String | Query)? = nil) : Nil
      database_change(Expression::DropView.new(name.to_s, DatabaseObjects.view_query(name, query)))
    end

    # Creates a view whose rows are stored (PostgreSQL, CockroachDB). With `with_data: false` it stays
    # empty, and unreadable, until `refresh_materialized_view`.
    def create_materialized_view(name : Symbol | String, query : String | Query, *, with_data : Bool = true) : Nil
      database_change(Expression::CreateView.new(name.to_s, DatabaseObjects.view_query(name, query),
        materialized: true, with_data: with_data))
    end

    # Reads the rows of a materialized view again. *concurrently* leaves it readable meanwhile, and needs a
    # unique index on the view. A rollback does nothing for it.
    def refresh_materialized_view(name : Symbol | String, *, concurrently : Bool = false) : Nil
      database_change(Expression::RefreshMaterializedView.new(name.to_s, concurrently: concurrently))
    end

    # Drops a materialized view. Give it the *query* (and `with_data:`, when it was created without) and a
    # rollback creates the view again; its indexes are not restored.
    def drop_materialized_view(name : Symbol | String, query : (String | Query)? = nil, *, with_data : Bool = true) : Nil
      database_change(Expression::DropView.new(name.to_s, DatabaseObjects.view_query(name, query),
        materialized: true, with_data: with_data))
    end

    # Creates an enum type holding *values*, in that order (PostgreSQL, CockroachDB). A column of it is
    # `enum_column :mood, type: :mood` in a table block, `add_column :mood, String, enum_type: :mood` in
    # `change_table`.
    #
    # ```
    # create_enum :mood, %w[sad ok happy]
    # ```
    def create_enum(name : Symbol | String, values : Array(String)) : Nil
      database_change(Expression::CreateEnum.new(name.to_s, values))
    end

    # Drops an enum type no column uses. Give it the type's *values* and a rollback creates it again.
    def drop_enum(name : Symbol | String, values : Array(String)? = nil) : Nil
      database_change(Expression::DropEnum.new(name.to_s, values))
    end

    # Adds a value to an enum type: last, or `before:` or `after:` a value it holds. No rollback undoes
    # it, as no database takes a value out of an enum type: in `change`, put it in `reversible`.
    def add_enum_value(name : Symbol | String, value : String, *, before : String? = nil, after : String? = nil) : Nil
      database_change(Expression::AddEnumValue.new(name.to_s, value, before: before, after: after))
    end

    # Renames a value of an enum type; the rows that hold it follow.
    def rename_enum_value(name : Symbol | String, *, from : String, to : String) : Nil
      database_change(Expression::RenameEnumValue.new(name.to_s, from, to))
    end

    # Enables a PostgreSQL extension; one that is enabled already stays as it is.
    #
    # ```
    # enable_extension "pgcrypto"
    # ```
    def enable_extension(name : Symbol | String) : Nil
      database_change(Expression::EnableExtension.new(name.to_s))
    end

    # Disables an extension; the database refuses while a column, index or function still uses it.
    def disable_extension(name : Symbol | String) : Nil
      database_change(Expression::DisableExtension.new(name.to_s))
    end

    # Creates a namespace, `CREATE SCHEMA` (PostgreSQL, CockroachDB): a view or an enum type is put in it
    # by its qualified name, `"audit.mood"`.
    def create_schema(name : Symbol | String) : Nil
      database_change(Expression::CreateNamespace.new(name.to_s))
    end

    # Drops a namespace that holds nothing; the database refuses one that does.
    def drop_schema(name : Symbol | String) : Nil
      database_change(Expression::DropNamespace.new(name.to_s))
    end

    # :nodoc:
    def self.view_query(name : Symbol | String, query : String?) : String?
      query
    end

    # :nodoc:
    def self.view_query(name : Symbol | String, query : Query) : String
      sql, params = query.to_sql
      return sql if params.empty?
      raise ArgumentError.new(
        "The query of the view #{name} binds #{params.size} value#{"s" unless params.size == 1}, and a view cannot " \
        "hold a bound value: write the view's query as a String, with the values in it")
    end
  end
end
