module CQL
  module ActiveRecord
    # `has_secure_token`: a random token kept in a column, set when the record is inserted.
    module SecureToken
      # The characters of a token: Base58, so it has no `0`, `O`, `I` or `l` to misread and no character a URL escapes.
      ALPHABET = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

      # The shortest token `has_secure_token` makes: 24 Base58 characters hold about 140 random bits.
      MINIMUM_LENGTH = 24

      # A token of *length* characters of `ALPHABET`, each drawn from `Random::Secure` without bias.
      def self.generate(length : Int32 = MINIMUM_LENGTH) : String
        raise ArgumentError.new("A secure token needs at least #{MINIMUM_LENGTH} characters, got #{length}") if length < MINIMUM_LENGTH
        String.build(length) do |io|
          length.times { io << ALPHABET[Random::Secure.rand(ALPHABET.size)] }
        end
      end

      # Declares a `String?` attribute *name* (unless the model declares one before the macro: it must be nilable)
      # that is given a random token when the record is inserted while it is nil or empty (by `save`, the instance
      # and class `create!`, `find_or_create_by` and association `create`; not by `insert_all` / `upsert_all`), and
      # `regenerate_<name>`, which replaces it. The column should have a unique index: a clash is unlikely but not
      # impossible.
      #
      # ```
      # class User
      #   include CQL::ActiveRecord::Model(Int64)
      #   db_context AppDB, :users
      #
      #   has_secure_token :api_token
      #   has_secure_token :invite_code, length: 36
      # end
      #
      # user = User.new
      # user.save!
      # user.api_token            # => "pX27zsMN2ViQKta1bGfLmVJE"
      # user.regenerate_api_token # writes and returns a new one
      # ```
      macro has_secure_token(name = :token, length = ::CQL::ActiveRecord::SecureToken::MINIMUM_LENGTH)
        {% unless name.is_a?(SymbolLiteral) %}
          {{ raise "CQL has_secure_token error in #{@type}: the attribute must be a symbol such as :api_token, got #{name}." }}
        {% end %}
        {% if length.is_a?(NumberLiteral) && length < 24 %}
          {{ raise "CQL has_secure_token error in #{@type}: `length:` for `#{name.id}` must be at least 24, got #{length}." }}
        {% end %}
        {% unless @type.has_method?(name.id.stringify) %}
          property {{ name.id }} : String?
        {% end %}
        {% @type.constant(:SECURE_TOKENS) << {name, length} %}

        # Gives `{{ name.id }}` a new random token and saves the record (with its validations and callbacks); returns
        # the token. Raises as `save!` does when the record cannot be saved, and then keeps the old token.
        def regenerate_{{ name.id }} : String
          previous = {{ name.id }}
          token = ::CQL::ActiveRecord::SecureToken.generate({{ length }})
          self.{{ name.id }} = token
          begin
            save!
          rescue ex
            self.{{ name.id }} = previous
            raise ex
          end
          token
        end
      end

      macro included
        SECURE_TOKENS = [] of Nil

        macro inherited
          SECURE_TOKENS = [] of Nil
        end

        # :nodoc:
        # Gives each `has_secure_token` attribute that is nil or empty its token; called before a record is inserted.
        def fill_secure_tokens! : Nil
          \{% for type in ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:SECURE_TOKENS) } %}
            \{% for token in type.constant(:SECURE_TOKENS) %}
              if \{{ token[0].id }}.nil? || \{{ token[0].id }}.try(&.empty?)
                self.\{{ token[0].id }} = ::CQL::ActiveRecord::SecureToken.generate(\{{ token[1] }})
              end
            \{% end %}
          \{% end %}
        end

        # :nodoc:
        # The same for the column values of a direct insert (`create!(**fields)`, `create!(Hash)`).
        def self.fill_secure_tokens(attrs : Hash(Symbol, DB::Any)) : Nil
          \{% for type in ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:SECURE_TOKENS) } %}
            \{% for token in type.constant(:SECURE_TOKENS) %}
              current = attrs[\{{ token[0] }}]?
              if current.nil? || current == ""
                attrs[\{{ token[0] }}] = ::CQL::ActiveRecord::SecureToken.generate(\{{ token[1] }})
              end
            \{% end %}
          \{% end %}
        end
      end
    end
  end
end
