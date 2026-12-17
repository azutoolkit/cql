module CQL
  class SchemaDump
    # :nodoc:
    # Reads from a SQLite `CREATE TABLE` statement what its pragmas do not report: the CHECK constraints, and
    # the names of the UNIQUE constraints; and from a `CREATE INDEX` statement its keys and its WHERE condition. It scans tokens, so a parenthesis or the word CHECK inside a string,
    # a quoted name or a comment is not taken for SQL.
    struct SqliteTableSql
      private record Token, kind : Symbol, text : String, start : Int32, stop : Int32

      private QUOTES = {'"' => '"', '`' => '`', '[' => ']'}

      @tokens : Array(Token)
      @comments = [] of Range(Int32, Int32)

      def initialize(@sql : String)
        @tokens = tokenize
      end

      # Every CHECK, on a column or on the table, with the name its `CONSTRAINT` gives it.
      def checks : Array(CheckInfo)
        found = [] of CheckInfo
        @tokens.each_with_index do |token, index|
          next unless keyword?(token, "CHECK") && @tokens[index + 1]?.try(&.text) == "("
          next unless close = closing(index + 1)
          found << CheckInfo.new(text_between(@tokens[index + 1].stop, @tokens[close].start), constraint_name(index))
        end
        found
      end

      # The name of the table's `CONSTRAINT name UNIQUE (columns)`, nil when it has none.
      def unique_name(columns : Array(String)) : String?
        @tokens.each_with_index do |token, index|
          next unless keyword?(token, "UNIQUE") && @tokens[index + 1]?.try(&.text) == "("
          next unless (name = constraint_name(index)) && (close = closing(index + 1))
          return name if same_names?(listed_names(index + 2, close), columns)
        end
      end

      # The collation *column* names in its definition, nil when it names none or names `BINARY`, the default.
      def collation(column : String) : String?
        definition = definitions.find { |tokens| named?(tokens.first, column) } || return
        definition.each_cons_pair do |word, name|
          next unless keyword?(word, "COLLATE") && name.kind.in?(:word, :name)
          return name.text.compare("BINARY", case_insensitive: true).zero? ? nil : name.text
        end
      end

      # The expression of the generated *column*: what stands in the parentheses after its `AS`.
      def generated(column : String) : String?
        open = @tokens.index { |token| token.kind == :mark && token.text == "(" } || return
        depth = 0
        first = nil.as(Token?)
        ((open + 1)...@tokens.size).each do |index|
          token = @tokens[index]
          first ||= token if depth.zero?
          if token.kind == :mark
            depth += 1 if token.text == "("
            depth -= 1 if token.text == ")"
            return if depth < 0
            first = nil if depth.zero? && token.text == ","
          elsif depth.zero? && keyword?(token, "AS") && first.try { |name| named?(name, column) }
            close = closing(index + 1) || return
            return text_between(@tokens[index + 1].stop, @tokens[close].start)
          end
        end
      end

      # Of a `CREATE INDEX` statement: the text of each key, in order, as it is written.
      def index_keys : Array(String)
        open = @tokens.index { |token| token.kind == :mark && token.text == "(" } || return [] of String
        close = closing(open) || return [] of String
        keys = [] of String
        start = @tokens[open].stop
        depth = 0
        ((open + 1)..close).each do |index|
          token = @tokens[index]
          next unless token.kind == :mark
          depth += 1 if token.text == "("
          depth -= 1 if token.text == ")" && index != close
          next unless index == close || (depth.zero? && token.text == ",")
          keys << text_between(start, token.start)
          start = token.stop
        end
        keys
      end

      # Of a `CREATE INDEX` statement: the condition after `WHERE`, nil when the index is on every row.
      def index_predicate : String?
        open = @tokens.index { |token| token.kind == :mark && token.text == "(" } || return
        close = closing(open) || return
        where = @tokens[close + 1]? || return
        text_between(where.stop, @sql.size).presence if keyword?(where, "WHERE")
      end

      private def named?(token : Token, column : String) : Bool
        token.kind.in?(:word, :name) && token.text.compare(column, case_insensitive: true).zero?
      end

      # The table's body cut at its top-level commas: one token list per column or table constraint,
      # without what stands in parentheses (a type's size, a CHECK's condition).
      private def definitions : Array(Array(Token))
        @definitions ||= cut_definitions
      end

      @definitions : Array(Array(Token))?

      private def cut_definitions : Array(Array(Token))
        open = @tokens.index { |token| token.kind == :mark && token.text == "(" } || return [] of Array(Token)
        parts = [[] of Token]
        depth = 0
        @tokens.each(within: (open + 1)..) do |token|
          depth += 1 if token.kind == :mark && token.text == "("
          depth -= 1 if token.kind == :mark && token.text == ")"
          break if depth < 0
          if depth.zero? && token.kind == :mark && token.text == ","
            parts << [] of Token
          elsif depth.zero? && !(token.kind == :mark && token.text == ")")
            parts.last << token
          end
        end
        parts.reject(&.empty?)
      end

      # SQLite matches column names without regard to case.
      private def same_names?(listed : Array(String), columns : Array(String)) : Bool
        listed.size == columns.size && listed.zip(columns).all? { |a, b| a.compare(b, case_insensitive: true).zero? }
      end

      # The SQL from *start* to *stop* without its comments: a `--` comment kept at the end would comment out
      # whatever the DDL writes after the condition.
      private def text_between(start : Int32, stop : Int32) : String
        position = start
        String.build do |str|
          @comments.each do |comment|
            next unless comment.begin >= position && comment.end <= stop
            str << @sql[position...comment.begin] << ' '
            position = comment.end
          end
          str << @sql[position...stop]
        end.strip
      end

      private def constraint_name(index : Int32) : String?
        return unless index >= 2 && keyword?(@tokens[index - 2], "CONSTRAINT")
        name = @tokens[index - 1]
        name.text if name.kind.in?(:word, :name)
      end

      # The first token after each comma: a column, whatever COLLATE or ASC follows it.
      private def listed_names(from : Int32, to : Int32) : Array(String)
        names = [] of String
        wanted = true
        (from...to).each do |index|
          token = @tokens[index]
          names << token.text if wanted
          wanted = token.text == "," && token.kind == :mark
        end
        names
      end

      private def closing(open : Int32) : Int32?
        depth = 0
        (open...@tokens.size).each do |index|
          token = @tokens[index]
          next unless token.kind == :mark
          depth += 1 if token.text == "("
          depth -= 1 if token.text == ")"
          return index if depth.zero?
        end
      end

      private def keyword?(token : Token, word : String) : Bool
        token.kind == :word && token.text.compare(word, case_insensitive: true).zero?
      end

      private def tokenize : Array(Token)
        tokens = [] of Token
        position = 0
        while position < @sql.size
          char = @sql[position]
          stop = token_end(char, position)
          if comment?(position)
            @comments << (position...stop)
          elsif !char.whitespace?
            tokens << Token.new(kind_of(char), text_of(char, position, stop), position, stop)
          end
          position = stop
        end
        tokens
      end

      private def comment?(position : Int32) : Bool
        pair = @sql[position, 2]
        pair == "--" || pair == "/*"
      end

      private def kind_of(char : Char) : Symbol
        if char == '\''
          :string
        elsif QUOTES.has_key?(char)
          :name
        elsif word_char?(char)
          :word
        else
          :mark
        end
      end

      private def text_of(char : Char, position : Int32, stop : Int32) : String
        return @sql[position...stop] unless closer = QUOTES[char]?
        @sql[position + 1...stop - 1].gsub("#{closer}#{closer}", closer)
      end

      # Where the token starting at *position* ends (exclusive).
      private def token_end(char : Char, position : Int32) : Int32
        if @sql[position, 2] == "--"
          (@sql.index('\n', position) || @sql.size - 1) + 1
        elsif @sql[position, 2] == "/*"
          (@sql.index("*/", position + 2) || @sql.size - 2) + 2
        elsif char == '\''
          quoted_end('\'', position)
        elsif closer = QUOTES[char]?
          quoted_end(closer, position)
        elsif word_char?(char)
          (position...@sql.size).find { |index| !word_char?(@sql[index]) } || @sql.size
        else
          position + 1
        end
      end

      # A doubled closing quote is the quote itself, not the end.
      private def quoted_end(closer : Char, position : Int32) : Int32
        index = position + 1
        while index < @sql.size
          if @sql[index] == closer
            return index + 1 unless @sql[index + 1]? == closer && closer != ']'
            index += 1
          end
          index += 1
        end
        @sql.size
      end

      private def word_char?(char : Char) : Bool
        char.letter? || char.number? || char == '_'
      end
    end
  end
end
