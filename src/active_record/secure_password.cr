require "crypto/bcrypt/password"

module CQL
  module ActiveRecord
    # `has_secure_password`: a password kept as a bcrypt digest, checked with `authenticate`.
    module SecurePassword
      @@cost : Int32 = Crypto::Bcrypt::DEFAULT_COST

      # The bcrypt work factor of new digests (default 11).
      def self.cost : Int32
        @@cost
      end

      # Sets the work factor, within `Crypto::Bcrypt::COST_RANGE` (4 to 31) or `ArgumentError`. Specs can lower it to
      # 4 to run faster; production keeps the default.
      def self.cost=(value : Int32) : Int32
        raise ArgumentError.new("bcrypt cost must be in #{Crypto::Bcrypt::COST_RANGE}, got #{value}") unless Crypto::Bcrypt::COST_RANGE.includes?(value)
        @@cost = value
      end

      # The longest password bcrypt reads: 72 bytes. Before Crystal 1.22.1 the standard library counted the string's
      # trailing NUL against that limit, so it raised `Crypto::Bcrypt::Error` for a 72-byte password: 71 there.
      {% if compare_versions(Crystal::VERSION, "1.22.1") >= 0 %}
        MAX_BYTES = Crypto::Bcrypt::PASSWORD_RANGE.end
      {% else %}
        MAX_BYTES = Crypto::Bcrypt::PASSWORD_RANGE.end - 1
      {% end %}

      # A password in memory. It shows as `[FILTERED]` when printed or inspected, so a logged record does not leak it.
      struct Plaintext
        getter value : String

        def initialize(@value : String)
        end

        def to_s(io : IO) : Nil
          io << "[FILTERED]"
        end

        def inspect(io : IO) : Nil
          to_s(io)
        end
      end

      # The bcrypt digest of *password*, or nil when it is too long for bcrypt.
      def self.digest(password : String) : String?
        return if password.bytesize > MAX_BYTES
        Crypto::Bcrypt::Password.create(password, cost: cost).to_s
      end

      # Whether *password* matches *digest*, compared in constant time. False for a nil, empty or malformed digest.
      def self.matches?(digest : String?, password : String) : Bool
        return false if digest.nil? || digest.empty? || password.empty? || password.bytesize > MAX_BYTES
        Crypto::Bcrypt::Password.new(digest).verify(password)
      rescue Crypto::Bcrypt::Error | ArgumentError | IndexError
        # A digest that is not bcrypt's: too few parts, a cost that is not a number, a short salt or digest
        false
      end

      # Declares a password attribute *name* (default `password`) stored as a bcrypt digest in `<name>_digest`, a
      # `String?` property left out of JSON and YAML, which the macro declares unless the model declares one before
      # it (then nilable, and serialized as the model says). The column must exist.
      #
      # - `<name>=` keeps the password in memory (never stored, never in JSON or YAML) and sets the digest; nil clears
      #   both, an empty string changes nothing.
      # - `<name>_confirmation=`, when given, must equal the password.
      # - `authenticate_<name>(password)` (and `authenticate` for the default name) returns the record when *password*
      #   matches the digest, else nil.
      # - Unless `validations: false`, three rules run: a password is required when the record is created or after
      #   it was set to nil, it is at most `MAX_BYTES` (72, or 71 before Crystal 1.22.1), and the confirmation, when
      #   given, matches. With `validations: false`, a longer password raises `ArgumentError` when it is set.
      #
      # ```
      # class User
      #   include CQL::ActiveRecord::Model(Int64)
      #   db_context AppDB, :users
      #
      #   property email : String = ""
      #   has_secure_password
      # end
      #
      # user = User.new
      # user.email = "ada@example.com"
      # user.password = "correct horse"
      # user.save!
      # User.find_by!(email: "ada@example.com").authenticate("correct horse") # => the user
      # ```
      macro has_secure_password(name = :password, validations = true)
        {% unless name.is_a?(SymbolLiteral) %}
          {{ raise "CQL has_secure_password error in #{@type}: the attribute must be a symbol such as :password, got #{name}." }}
        {% end %}
        {% unless validations.is_a?(BoolLiteral) %}
          {{ raise "CQL has_secure_password error in #{@type}: `validations:` must be true or false, got #{validations}." }}
        {% end %}
        {% digest = "#{name.id}_digest".id %}
        {% confirmation = "#{name.id}_confirmation".id %}
        {% unless @type.has_method?(digest.stringify) %}
          @[JSON::Field(ignore: true)]
          @[YAML::Field(ignore: true)]
          property {{ digest }} : String?
        {% end %}

        @[DB::Field(ignore: true)]
        @[JSON::Field(ignore: true)]
        @[YAML::Field(ignore: true)]
        @{{ name.id }}_cleared : Bool = false

        @[DB::Field(ignore: true)]
        @[JSON::Field(ignore: true)]
        @[YAML::Field(ignore: true)]
        @{{ name.id }} : ::CQL::ActiveRecord::SecurePassword::Plaintext? = nil

        @[DB::Field(ignore: true)]
        @[JSON::Field(ignore: true)]
        @[YAML::Field(ignore: true)]
        @{{ confirmation }} : ::CQL::ActiveRecord::SecurePassword::Plaintext? = nil

        # The password set on this object, nil once it was loaded from the database.
        def {{ name.id }} : String?
          @{{ name.id }}.try(&.value)
        end

        # Sets the password and its digest; nil clears both, an empty string changes nothing.
        def {{ name.id }}=(value : String?) : String?
          if value.nil?
            @{{ name.id }} = nil
            @{{ name.id }}_cleared = true
            self.{{ digest }} = nil
          elsif !value.empty?
            {% unless validations %}
              if value.bytesize > ::CQL::ActiveRecord::SecurePassword::MAX_BYTES
                raise ArgumentError.new("{{ name.id }} is longer than #{::CQL::ActiveRecord::SecurePassword::MAX_BYTES} bytes")
              end
            {% end %}
            @{{ name.id }} = ::CQL::ActiveRecord::SecurePassword::Plaintext.new(value)
            @{{ name.id }}_cleared = false
            if hashed = ::CQL::ActiveRecord::SecurePassword.digest(value)
              self.{{ digest }} = hashed
            end
          end
          value
        end

        def {{ confirmation }} : String?
          @{{ confirmation }}.try(&.value)
        end

        def {{ confirmation }}=(value : String?) : String?
          @{{ confirmation }} = value.try { |text| ::CQL::ActiveRecord::SecurePassword::Plaintext.new(text) }
          value
        end

        # This record when *password* matches the stored digest, else nil.
        def authenticate_{{ name.id }}(password : String) : self?
          self if ::CQL::ActiveRecord::SecurePassword.matches?({{ digest }}, password)
        end

        {% if name == :password %}
          # This record when *password* matches the stored digest, else nil.
          def authenticate(password : String) : self?
            authenticate_password(password)
          end
        {% end %}

        {% if validations %}
          validate_with :__cql_validate_secure_{{ name.id }}

          # :nodoc:
          private def __cql_validate_secure_{{ name.id }} : Nil
            plaintext = @{{ name.id }}.try(&.value)
            if (new_record? || @{{ name.id }}_cleared) && {{ digest }}.nil? && (plaintext.nil? || plaintext.bytesize <= ::CQL::ActiveRecord::SecurePassword::MAX_BYTES)
              errors.add(:{{ name.id }}, "{{ name.id }} is required", :presence)
            end
            if plaintext && plaintext.bytesize > ::CQL::ActiveRecord::SecurePassword::MAX_BYTES
              errors.add(:{{ name.id }}, "{{ name.id }} is too long (maximum is #{::CQL::ActiveRecord::SecurePassword::MAX_BYTES} bytes)", :too_long)
            end
            if plaintext && (confirmed = @{{ confirmation }}) && confirmed.value != plaintext
              errors.add(:{{ confirmation }}, "{{ confirmation }} doesn't match {{ name.id }}", :confirmation)
            end
          end
        {% end %}
      end
    end
  end
end
