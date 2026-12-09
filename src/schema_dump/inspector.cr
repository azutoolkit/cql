module CQL
  class SchemaDump
    # :nodoc:
    # Reads the tables of a database for `SchemaDump`. Each dialect names its own (`Dialect#schema_inspector`).
    abstract class Inspector
      def initialize(@db : Reader)
      end

      # Every table of the current database (or schema), with its columns and foreign keys.
      abstract def tables : Array(TableInfo)

      # The name of the Crystal type a column of *sql_type* is read as; `String` for a type it does not know.
      abstract def crystal_type(sql_type : String) : String

      # One `ForeignKeyInfo` per constraint from *rows* of `{constraint, column, referenced table,
      # referenced column, on_update, on_delete}`, one per column and in key order.
      private def group_foreign_keys(rows : Array({String, String, String, String, String, String})) : Array(ForeignKeyInfo)
        keys = {} of String => ForeignKeyInfo
        rows.each do |(constraint, column, referenced_table, referenced_column, on_update, on_delete)|
          key = keys[constraint] ||= ForeignKeyInfo.new([] of String, referenced_table, [] of String,
            on_delete: on_delete, on_update: on_update)
          key.columns << column
          key.references_columns << referenced_column
        end
        keys.values
      end

      private def rule_name(rule : String) : String
        rule.downcase.gsub(" ", "_")
      end
    end
  end
end
