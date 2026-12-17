# crystal-sqlite3 builds a new String for every column name of every row it maps (`DB::Serializable` asks
# `ResultSet#column_name` per column, per row). A prepared statement keeps the names it has built and gives
# them back while SQLite still reports the same bytes, so a statement SQLite re-prepared after a schema
# change (`SELECT *` over an altered table) reads its new names.
#
# Applies when `sqlite3` is required before `cql`, as the SQLite dialect's error mapping already expects, and
# only to a driver shaped like the ones this was checked against (crystal-sqlite3 0.21.0 and 0.24.0): another
# shape is left as it is. Columns are read in order (`DB::ResultSet#each_column`); a name asked for before the
# ones in front of it is built as the driver builds it.
{% if @top_level.has_constant?(:SQLite3) && SQLite3.has_constant?(:Statement) && SQLite3.has_constant?(:ResultSet) &&
        SQLite3::ResultSet.has_method?(:sqlite3_statement) && SQLite3::ResultSet.has_method?(:column_name) &&
        @top_level.has_constant?(:LibSQLite3) && LibSQLite3.has_method?(:column_name) %}
  class SQLite3::Statement
    @cql_column_names : Array(String)?

    # :nodoc:
    def cql_column_name(index : Int32) : String
      current = LibSQLite3.column_name(self, index)
      return String.new(current) if current.null?

      names = @cql_column_names ||= [] of String
      if (known = names[index]?) && LibC.strcmp(current, known) == 0
        return known
      end

      name = String.new(current)
      if index < names.size
        names[index] = name
      elsif index == names.size
        names << name
      end
      name
    end
  end

  class SQLite3::ResultSet
    def column_name(index) : String
      sqlite3_statement.cql_column_name(index.to_i32)
    end
  end
{% end %}
