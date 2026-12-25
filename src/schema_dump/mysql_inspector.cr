require "./inspector"

module CQL
  class SchemaDump
    # :nodoc:
    # Reads the current MySQL database with `DESCRIBE` and `INFORMATION_SCHEMA`. Each query
    # finishes before the next starts, so one connection is enough.
    class MysqlInspector < Inspector
      # The rows of `OptionRow`. MySQL 8 sends DATA_TYPE as a long text the driver cannot read in the binary
      # protocol, and an unsized CHAR cast stays long text: it is cast to CHAR(64).
      COLUMN_OPTIONS_SQL = <<-SQL
        SELECT COLUMN_NAME, CAST(DATA_TYPE AS CHAR(64)), COLLATION_NAME, COLUMN_COMMENT, CAST(DATETIME_PRECISION AS SIGNED)
        FROM INFORMATION_SCHEMA.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?
        SQL

      def initialize(db : Reader, @dialect : Expression::MySqlDialect)
        super(db)
      end

      # One row of `INFORMATION_SCHEMA.STATISTICS`: index, NON_UNIQUE, column (nil for an expression), whether
      # only a prefix of the column is indexed, COLLATION (`D` descending) and INDEX_TYPE.
      alias IndexRow = {String, Int64, String?, Int64, String?, String}

      # What the index rows of one table say. MySQL has one object for a unique index and a UNIQUE constraint:
      # on one column it is the column's `unique: true`, on several a unique constraint.
      record Indexes, unique_columns = [] of String, unique_constraints = [] of UniqueInfo,
        indexes = [] of IndexInfo, notes = [] of String

      # Sorts *rows* (in index and key order) into what the dump writes, leaving out the primary key and the
      # index MySQL creates for a foreign key in *foreign_keys* (constraint => columns): it is on the key's
      # columns and named after the constraint or, for a constraint MySQL named, after the first column.
      def self.classify(rows : Array(IndexRow), foreign_keys = {} of String => Array(String)) : Indexes
        result = Indexes.new
        rows.group_by(&.first).each do |name, parts|
          columns = parts.map(&.[2])
          next if name == "PRIMARY"
          next if parts.first[1] != 0 && foreign_keys.any? { |key, key_columns| key_columns == columns && name.in?(key, key_columns.first) }
          other = "indexes a prefix of a column" if parts.any? { |part| part[3] != 0 }
          other ||= "uses #{parts.first[5].downcase}" unless parts.first[5].upcase == "BTREE"
          reason = unwritable(columns.includes?(nil), parts.any? { |part| part[4] == "D" }, other)
          if reason
            result.notes << "index #{name.dump} is not dumped: it #{reason}"
          elsif parts.first[1] != 0
            result.indexes << IndexInfo.new(name, columns.compact, false)
          elsif columns.size == 1
            result.unique_columns << columns.compact.first
          else
            result.unique_constraints << UniqueInfo.new(columns.compact, name)
          end
        end
        result
      end

      # One row of `INFORMATION_SCHEMA.COLUMNS`: column, DATA_TYPE, COLLATION_NAME, COLUMN_COMMENT and
      # DATETIME_PRECISION.
      alias OptionRow = {String, String, String?, String, Int64?}

      record ColumnOptions, collation : String? = nil, comment : String? = nil, precision : Int32? = nil

      # What the dump writes beside each column's type. Every text column of MySQL reports a collation: only
      # one that differs from the table's (*table_collation*) was asked for. A timestamp reports its digits
      # unless they are the 3 CQL declares, and an empty comment is no comment.
      def self.column_options(rows : Array(OptionRow), table_collation : String?) : Hash(String, ColumnOptions)
        rows.to_h do |(name, data_type, collation, comment, digits)|
          precision = digits.to_i32 if digits && digits != 3 && data_type.downcase.in?("datetime", "timestamp")
          {name, ColumnOptions.new(collation == table_collation ? nil : collation, comment.presence, precision)}
        end
      end

      private def self.unwritable(expression : Bool, descending : Bool, other : String?) : String?
        if expression
          "indexes an expression"
        elsif descending
          "has a descending column"
        else
          other
        end
      end

      # `SHOW TABLES` without the views it lists. Whatever else it lists stays (MariaDB has table types of its own).
      TABLE_NAMES_SQL = "SELECT TABLE_NAME FROM INFORMATION_SCHEMA.TABLES " \
                        "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE <> 'VIEW' ORDER BY TABLE_NAME"

      VIEWS_SQL = "SELECT TABLE_NAME, VIEW_DEFINITION FROM INFORMATION_SCHEMA.VIEWS " \
                  "WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME"

      def table_names : Array(String)
        @db.query_all(TABLE_NAMES_SQL, as: String)
      end

      def views : Array(ViewInfo)
        self.class.view_infos(@db.query_all(VIEWS_SQL, as: {String, String?}))
      end

      # `VIEW_DEFINITION` is NULL for an account that may not see it (`SHOW VIEW`).
      def self.view_infos(rows : Array({String, String?})) : Array(ViewInfo)
        rows.map { |(name, definition)| ViewInfo.new(name, definition || "") }
      end

      # Text MySQL quotes: a string or a name, with whatever stands in it.
      QUOTED = /'(?:[^'\\]|\\.|'')*+'|"(?:[^"\\]|\\.|"")*+"|`(?:[^`]|``)*+`/

      # A generated column's line in `SHOW CREATE TABLE`. The expression ends at the parenthesis that closes it: one
      # in a string or a name does not count, nor do these words in an enum's values or a comment.
      GENERATED_COLUMN = /
        ^[ ]{2}(?<name>`(?:[^`]|``)++`|"(?:[^"]|"")++")[ ]
        (?:(?!GENERATED[ ]ALWAYS[ ]AS[ ]\()[^'"`\n]|#{QUOTED})*+
        GENERATED[ ]ALWAYS[ ]AS[ ](?<expression>\((?:[^()'"`]|#{QUOTED}|(?&expression))*+\))[ ](?<kept>VIRTUAL|STORED)
      /mx

      # Each generated column's expression and whether it is stored, from the table's `SHOW CREATE TABLE`.
      # `INFORMATION_SCHEMA.COLUMNS` has them too, but MySQL 8 escapes the quotes there and garbles any letter
      # outside ASCII.
      def self.generated_columns(create_table : String) : Hash(String, {String, Bool})
        create_table.scan(GENERATED_COLUMN).to_h do |match|
          quote = match["name"][0]
          name = match["name"][1...-1].gsub("#{quote}#{quote}", quote)
          {name, {match["expression"][1...-1], match["kept"] == "STORED"}}
        end
      end

      # The expression and kind of *table*'s column *name* in *found*, nil for one that is written. *extra* (`STORED
      # GENERATED`, `VIRTUAL GENERATED`) tells a generated column too: one missing from *found* is refused, not taken
      # for a plain one.
      def self.generated_column(found : Hash(String, {String, Bool}), table : String, name : String, extra : String?) : {String, Bool}?
        return found[name] if found.has_key?(name)
        return unless extra.to_s.upcase.includes?(" GENERATED")
        raise Error.new("Cannot dump table #{table.dump}: could not read the expression of the generated column #{name.dump} from SHOW CREATE TABLE")
      end

      private def create_table_statement(table_name : String) : String
        @db.query_all("SHOW CREATE TABLE #{@dialect.quote_identifier(table_name)}", as: {String, String}).first.last
      end

      # Whether *extra*, the last column of `DESCRIBE`, says the column counts itself.
      def self.auto_increment?(extra : String?) : Bool
        extra.to_s.downcase.includes?("auto_increment")
      end

      TEXT_TYPES = {"text", "tinytext", "mediumtext", "longtext"}
      # The length of the `VARCHAR` CQL declares for a String.
      DEFAULT_VARCHAR_SIZE = 255

      # Whether *declared* is a type of the TEXT family, as `DESCRIBE` writes it. CQL's String is `VARCHAR(255)` on
      # MySQL, so such a column has to be declared with `sql_type: :text`.
      def self.text_type?(declared : String) : Bool
        declared.downcase.in?(TEXT_TYPES)
      end

      # The length of a `varchar(n)`, nil for the one CQL declares by default and for any other type.
      def self.varchar_size(declared : String) : Int32?
        size = declared.match(/\Avarchar\((\d+)\)\z/i).try(&.[1].to_i)
        size unless size == DEFAULT_VARCHAR_SIZE
      end

      # What the dump says of a TEXT type of another capacity, which the table DSL has no word for.
      def self.text_capacity_note(name : String, declared : String) : String?
        return if !text_type?(declared) || declared.downcase == "text"
        "column #{name.dump} is #{declared.upcase} in the database and is written as TEXT: the table DSL has no word for it"
      end

      def read_table(table_name : String) : TableInfo
        table_info = TableInfo.new(table_name)
        foreign_key_rows = mysql_foreign_key_rows(table_name)
        key_columns = foreign_key_rows.group_by(&.first).transform_values(&.map(&.[1]))
        indexes = self.class.classify(mysql_index_rows(table_name), key_columns)

        options = mysql_column_options(table_name)
        generated = self.class.generated_columns(create_table_statement(table_name))

        # Get columns
        @db.query_each("DESCRIBE #{@dialect.quote_identifier(table_name)}") do |col_rs|
          column_name = col_rs.read(String)
          column_type = col_rs.read(String)
          nullable = col_rs.read(String) == "YES"
          key = col_rs.read(String?)
          default_value = col_rs.read(String?)
          extra = col_rs.read(String?)

          is_primary = key == "PRI"
          expression = self.class.generated_column(generated, table_name, column_name, extra)
          decimal = Inspector.decimal_size(column_type)

          column_info = ColumnInfo.new(
            name: column_name,
            type: crystal_type(column_type),
            sql_type: self.class.text_type?(column_type) ? SQLType::Text : nil,
            size: self.class.varchar_size(column_type),
            nullable: nullable,
            default: default_value,
            primary_key: is_primary,
            auto_increment: self.class.auto_increment?(extra),
            unique: indexes.unique_columns.includes?(column_name),
            collation: options[column_name]?.try(&.collation),
            comment: options[column_name]?.try(&.comment),
            precision: decimal.try(&.first) || options[column_name]?.try(&.precision),
            scale: decimal.try(&.last),
            values: Inspector.enum_values(column_type),
            generated: expression.try(&.first),
            stored: expression.try(&.last) != false
          )
          table_info.columns << column_info
          self.class.text_capacity_note(column_name, column_type).try { |note| table_info.notes << note }
        end

        table_info.foreign_keys.concat(mysql_foreign_keys(foreign_key_rows))
        table_info.primary_key = mysql_primary_key(table_name)
        table_info.comment = mysql_table_comment(table_name)
        table_info.unique_constraints.concat(indexes.unique_constraints)
        table_info.indexes.concat(indexes.indexes)
        table_info.notes.concat(indexes.notes)
        read_checks(table_info)

        table_info
      end

      private def mysql_column_options(table_name : String) : Hash(String, ColumnOptions)
        table_collation = @db.query_all(<<-SQL, table_name, as: String?).first?
          SELECT TABLE_COLLATION FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?
          SQL
        rows = @db.query_all(COLUMN_OPTIONS_SQL, table_name, as: {String, String, String?, String, Int64?})
        self.class.column_options(rows, table_collation)
      end

      # The rules are in REFERENTIAL_CONSTRAINTS; KEY_COLUMN_USAGE has the columns, in key order.
      private def mysql_foreign_key_rows(table_name : String) : Array({String, String, String, String, String, String})
        @db.query_all(<<-SQL, table_name, as: {String, String, String, String, String, String})
          SELECT kcu.CONSTRAINT_NAME, kcu.COLUMN_NAME, kcu.REFERENCED_TABLE_NAME, kcu.REFERENCED_COLUMN_NAME,
                 rc.UPDATE_RULE, rc.DELETE_RULE
          FROM INFORMATION_SCHEMA.KEY_COLUMN_USAGE kcu
          JOIN INFORMATION_SCHEMA.REFERENTIAL_CONSTRAINTS rc
            ON rc.CONSTRAINT_SCHEMA = kcu.CONSTRAINT_SCHEMA
            AND rc.CONSTRAINT_NAME = kcu.CONSTRAINT_NAME
            AND rc.TABLE_NAME = kcu.TABLE_NAME
          WHERE kcu.TABLE_SCHEMA = DATABASE()
          AND rc.CONSTRAINT_SCHEMA = DATABASE()
          AND kcu.TABLE_NAME = ?
          AND kcu.REFERENCED_TABLE_NAME IS NOT NULL
          ORDER BY kcu.CONSTRAINT_NAME, kcu.ORDINAL_POSITION
          SQL
      end

      private def mysql_foreign_keys(rows : Array({String, String, String, String, String, String})) : Array(ForeignKeyInfo)
        group_foreign_keys(rows.map do |(name, column, referenced_table, referenced_column, on_update, on_delete)|
          {name, column, referenced_table, referenced_column, rule_name(on_update), rule_name(on_delete)}
        end)
      end

      private def mysql_index_rows(table_name : String) : Array(IndexRow)
        @db.query_all(<<-SQL, table_name, as: {String, Int64, String?, Int64, String?, String})
          SELECT INDEX_NAME, CAST(NON_UNIQUE AS SIGNED), COLUMN_NAME, CAST(SUB_PART IS NOT NULL AS SIGNED),
                 COLLATION, INDEX_TYPE
          FROM INFORMATION_SCHEMA.STATISTICS
          WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?
          ORDER BY INDEX_NAME, SEQ_IN_INDEX
          SQL
      end

      # An empty comment is no comment.
      private def mysql_table_comment(table_name : String) : String?
        @db.query_all(
          "SELECT TABLE_COMMENT FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?",
          table_name, as: String?).first?.presence
      end

      private def mysql_primary_key(table_name : String) : Array(String)
        @db.query_all(<<-SQL, table_name, as: String)
          SELECT COLUMN_NAME FROM INFORMATION_SCHEMA.STATISTICS
          WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND INDEX_NAME = 'PRIMARY'
          ORDER BY SEQ_IN_INDEX
          SQL
      end

      # CQL's MySQL DDL writes no CHECK (`MySqlDialect#define_check_constraint` raises), so a check is a note in
      # the dump, not a line that would stop the schema from building. `CHECK_CONSTRAINTS` is there from MySQL
      # 8.0.16 and MariaDB 10.2; an older server enforces no check.
      private def read_checks(table : TableInfo) : Nil
        rows = @db.query_all(<<-SQL, table.name, as: {String, String})
          SELECT cc.CONSTRAINT_NAME, cc.CHECK_CLAUSE
          FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS tc
          JOIN INFORMATION_SCHEMA.CHECK_CONSTRAINTS cc
            ON cc.CONSTRAINT_SCHEMA = tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME = tc.CONSTRAINT_NAME
          WHERE tc.TABLE_SCHEMA = DATABASE() AND tc.TABLE_NAME = ? AND tc.CONSTRAINT_TYPE = 'CHECK'
          ORDER BY cc.CONSTRAINT_NAME
          SQL
        rows.each do |(name, clause)|
          table.notes << "check constraint #{name.dump} (#{clause.dump}) is not dumped: CQL's MySQL DDL writes no CHECK"
        end
      rescue error
        # The driver raises the server's message as a plain exception: only "no such table" is expected here.
        raise error unless error.message.to_s.includes?("CHECK_CONSTRAINTS")
        table.notes << "check constraints are not dumped: this server has no INFORMATION_SCHEMA.CHECK_CONSTRAINTS"
      end

      # `DESCRIBE` reports the type with its size.
      def crystal_type(sql_type : String) : String
        return "BigDecimal" if Inspector.decimal_size(sql_type)
        normalized_type = sql_type.upcase.gsub(/\(\d+\)/, "").strip # without a size such as (255)
        case normalized_type
        when "INT"             then "Int32"
        when "BIGINT"          then "Int64"
        when "INT UNSIGNED"    then "UInt32"
        when "BIGINT UNSIGNED" then "UInt64"
        when "FLOAT"           then "Float32"
        when "DOUBLE"          then "Float64"
        when "VARCHAR", "TEXT" then "String"
        when "TINYINT"         then "Bool"
        when "DATETIME"        then "Time"
        when "DATE"            then "Date"
        when "TIME"            then "Time::Span"
        when "BLOB"            then "Slice(UInt8)"
        when "JSON"            then "JSON::Any"
        else                        "String"
        end
      end
    end
  end
end
