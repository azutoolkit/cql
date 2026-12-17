module Expression
  # The text of a SQL comment a query carries (`annotate`, `optimizer_hints`): trimmed, not empty, on one line,
  # and unable to end the comment it is written in.
  module SqlComment
    def self.text(value : String, kind : String) : String
      text = value.strip
      raise ArgumentError.new("#{kind.capitalize} is empty") if text.empty?
      if text.includes?("*/") || text.includes?("/*")
        raise ArgumentError.new("#{kind.capitalize} #{value.inspect} may not contain /* or */")
      end
      if text.each_char.any? { |char| char.control? || char.in?('\u2028', '\u2029') }
        raise ArgumentError.new("#{kind.capitalize} #{value.inspect} may not contain line breaks or control characters")
      end
      text
    end
  end
end
