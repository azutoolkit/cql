module CQL
  class SchemaDump
    # :nodoc:
    # Reads the tables of a database for `SchemaDump`. Each dialect names its own (`Dialect#schema_inspector`).
    abstract class Inspector
      # A lenient inspector reports what it cannot read as a note on the table instead of raising, so one odd
      # table does not stop a reader of another (`CQL::Database`); the dump is strict.
      property? lenient : Bool = false

      def initialize(@db : Reader)
      end

      # The names of the tables of the current database (or schema).
      abstract def table_names : Array(String)

      # The table named *table_name*, which exists, with its columns, keys, indexes and constraints.
      abstract def read_table(table_name : String) : TableInfo

      # Every table of the current database (or schema).
      def tables : Array(TableInfo)
        table_names.map { |name| read_table(name) }
      end

      # The table named exactly *table_name*, nil when the database has none.
      def table(table_name : String) : TableInfo?
        read_table(table_name) if table_names.includes?(table_name)
      end

      # The precision and scale of a declared decimal type (`NUMERIC(10, 2)`, `decimal(8)`), nil for
      # another type; each is nil where the declaration leaves it out. MySQL's `unsigned` and `zerofill`
      # after it are read past: the table DSL has no word for them.
      def self.decimal_size(declared : String) : {Int32?, Int32?}?
        match = declared.match(/\A\s*(?:NUMERIC|DECIMAL)\s*(?:\(\s*(\d+)\s*(?:,\s*(\d+)\s*)?\))?(?:\s+(?:UNSIGNED|ZEROFILL))*\s*\z/i) || return
        {match[1]?.try(&.to_i), match[2]?.try(&.to_i)}
      end

      # Whether *declared* is a time of day (`TIME`, `TIME(3)`), and the fractional digits it names.
      def self.time_of_day(declared : String) : {Bool, Int32?}
        match = declared.match(/\A\s*TIME\s*(?:\(\s*(\d)\s*\))?(?:\s+WITHOUT\s+TIME\s+ZONE)?\s*\z/i) || return {false, nil}
        {true, match[1]?.try(&.to_i)}
      end

      # The values of a MySQL `enum('a','b')` type as `DESCRIBE` writes it, nil for any other type. A quote
      # inside a value is doubled there, and a backslash is written twice.
      def self.enum_values(declared : String) : Array(String)?
        match = declared.match(/\A\s*enum\((.*)\)\s*\z/im) || return
        match[1].scan(/'((?:[^'\\]|''|\\.)*)'/m).map do |value|
          value[1].gsub(/''|\\(.)/m) { |escaped| escaped == "''" ? "'" : escaped[1].to_s }
        end
      end

      # The views of the current database (or schema), by name.
      abstract def views : Array(ViewInfo)

      # The enum types of the current schema, by name; none where the database has no such types.
      def enums : Array(EnumInfo)
        [] of EnumInfo
      end

      # The names of the enabled extensions; none where the database has no extensions.
      def extensions : Array(String)
        [] of String
      end

      # The names of the database's namespaces (`CREATE SCHEMA`), the system's own left out; none where a
      # database has no namespaces.
      def namespaces : Array(String)
        [] of String
      end

      # The name of the Crystal type a column of *sql_type* is read as; `String` for a type it does not know.
      abstract def crystal_type(sql_type : String) : String

      # One `ForeignKeyInfo` per constraint from *rows* of `{constraint, column, referenced table,
      # referenced column, on_update, on_delete}`, one per column and in key order.
      private def group_foreign_keys(rows : Array({String, String, String, String, String, String})) : Array(ForeignKeyInfo)
        keys = {} of String => ForeignKeyInfo
        rows.each do |(constraint, column, referenced_table, referenced_column, on_update, on_delete)|
          key = keys[constraint] ||= ForeignKeyInfo.new([] of String, referenced_table, [] of String,
            on_delete: on_delete, on_update: on_update, name: constraint)
          key.columns << column
          key.references_columns << referenced_column
        end
        keys.values
      end

      # Why the table DSL cannot write an index, nil when it can: its keys are ascending.
      private def unwritable_index(descending : Bool, other : String? = nil) : String?
        descending ? "has a descending column" : other
      end

      # One `UniqueInfo` per constraint from *rows* of `{constraint, column}` in key order; a constraint on one
      # column is returned apart, as the column's own `unique: true`.
      private def group_unique_constraints(rows : Array({String, String})) : {Array(String), Array(UniqueInfo)}
        grouped = rows.group_by(&.first).transform_values(&.map(&.last))
        single, several = grouped.partition { |_, columns| columns.size == 1 }
        {single.map(&.last.first), several.map { |name, columns| UniqueInfo.new(columns, name) }}
      end

      private def rule_name(rule : String) : String
        rule.downcase.gsub(" ", "_")
      end
    end
  end
end
