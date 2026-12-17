module Expression
  # :nodoc:
  # Splits a SQL file into its statements, for a driver that runs one statement per call. A `;` ends a
  # statement unless it is in a string, a quoted name or a comment, or inside a trigger's body, which ends
  # at `; END;`. Statements made of comments only are dropped.
  struct SqliteScript
    private CLOSERS  = {'\'' => '\'', '"' => '"', '`' => '`', '[' => ']'}
    private TRIGGER  = /\A\s*CREATE\s+(TEMP(ORARY)?\s+)?TRIGGER\b/i
    private BODY_END = /;\s*END\s*\z/i

    def self.statements(text : String) : Array(String)
      new(text).statements
    end

    def initialize(text : String)
      @reader = Char::Reader.new(text)
      @statements = [] of String
      @current = IO::Memory.new
      @code = IO::Memory.new # the statement without its comments: what decides where it ends
    end

    def statements : Array(String)
      while @reader.has_next?
        char = @reader.current_char
        if closer = CLOSERS[char]?
          quoted(closer)
        elsif char == '-' && @reader.peek_next_char == '-'
          comment { |current, _previous| current == '\n' }
        elsif char == '/' && @reader.peek_next_char == '*'
          comment { |current, previous| current == '/' && previous == '*' }
        else
          take(char)
          finish if char == ';' && complete?
        end
      end
      finish
      @statements
    end

    private def take(char : Char) : Nil
      @current << char
      @code << char
      @reader.next_char
    end

    # Copies a quoted run up to its closing character; a doubled closer is part of the run.
    private def quoted(closer : Char) : Nil
      take(@reader.current_char)
      while @reader.has_next?
        char = @reader.current_char
        take(char)
        next unless char == closer
        break unless @reader.has_next? && @reader.current_char == closer
        take(closer)
      end
    end

    # Copies a comment into the statement's text, not into its code, up to and including the character
    # for which the block, given it and the one before it inside the comment, says the comment ends.
    private def comment(& : Char, Char? -> Bool) : Nil
      2.times { @current << @reader.current_char; @reader.next_char }
      previous = nil
      while @reader.has_next?
        current = @reader.current_char
        @current << current
        @reader.next_char
        break if yield current, previous
        previous = current
      end
      @code << ' '
    end

    private def complete? : Bool
      code = @code.to_s
      !code.matches?(TRIGGER) || code.rstrip.rchop(';').matches?(BODY_END)
    end

    private def finish : Nil
      code = @code.to_s.strip
      text = @current.to_s.strip
      @current.clear
      @code.clear
      @statements << text.rchop(';').rstrip unless code.empty? || code == ";"
    end
  end
end
