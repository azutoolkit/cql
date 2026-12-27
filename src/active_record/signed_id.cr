require "base64"
require "crypto/subtle"
require "json"
require "openssl/hmac"

module CQL
  module ActiveRecord
    # Signed ids: a tamper-proof token that names one record, for links that must not let a reader guess another
    # record's id (an invitation, an unsubscribe link). It is signed with `CQL.config.signed_id_secret`, not encrypted:
    # the id inside can be read, not changed.
    #
    # ```
    # token = user.signed_id(expires_in: 15.minutes, purpose: "password_reset")
    # User.find_signed(token, purpose: "password_reset")  # => the user, or nil
    # User.find_signed!(token, purpose: "password_reset") # raises CQL::InvalidSignature
    # ```
    module SignedId
      # The shortest secret `signed_id` accepts, in bytes. Make it random: `openssl rand -hex 32`.
      MINIMUM_SECRET_BYTES = 32

      # The longest token `find_signed` reads; a longer one is refused before it is hashed.
      MAXIMUM_TOKEN_BYTES = 4096

      private BASE64URL = /\A[A-Za-z0-9_-]+\z/

      # :nodoc:
      # The token of *payload* signed with *secret* for *scope*: `payload.signature`, both base64url without padding
      # (an alphabet without `.`). The scope is signed, not written, so the token does not show it.
      def self.sign(payload : String, secret : String, scope : String) : String
        encoded = Base64.urlsafe_encode(payload, padding: false)
        "#{encoded}.#{signature(encoded, secret, scope)}"
      end

      # :nodoc:
      # The payload of *token* when its signature matches *secret* and *scope*, else nil.
      def self.verify(token : String, secret : String, scope : String) : String?
        return if token.bytesize > MAXIMUM_TOKEN_BYTES
        parts = token.split('.')
        return unless parts.size == 2
        encoded, given = parts
        return unless BASE64URL.matches?(encoded) && BASE64URL.matches?(given)
        expected = signature(encoded, secret, scope)
        return unless given.bytesize == expected.bytesize && Crypto::Subtle.constant_time_compare(given, expected)
        String.new(Base64.decode(encoded))
      rescue Base64::Error
        nil
      end

      # :nodoc:
      def self.secret!(secret : String?, model : String) : String
        unless secret && secret.bytesize >= MINIMUM_SECRET_BYTES
          raise CQL::Error.new("#{model} signed ids need a secret of at least #{MINIMUM_SECRET_BYTES} bytes: set CQL.config.signed_id_secret (from an environment variable, not the source), or define #{model}.signed_id_secret")
        end
        secret
      end

      private def self.signature(encoded : String, secret : String, scope : String) : String
        Base64.urlsafe_encode(OpenSSL::HMAC.digest(:sha256, secret, "cql.signed_id|#{scope}|#{encoded}"), padding: false)
      end

      macro included
        # The secret signed ids of this model are signed with; define it on a model to give the model its own.
        def self.signed_id_secret : String?
          CQL.config.signed_id_secret
        end

        # :nodoc:
        # What a token is bound to besides its purpose: the schema and table, so a token of one table is not taken by
        # another (a single-table inheritance subclass shares its parent's).
        def self.cql_signed_id_scope : String
          "#{schema.name}.#{table}"
        end

        # A token naming this record, for `find_signed`. *purpose* must be given again to find it; *expires_in* or
        # *expires_at* make it stop working after that time (give one of them). Raises for a record that is not
        # saved, and when no secret of at least `MINIMUM_SECRET_BYTES` bytes is configured.
        def signed_id(expires_in : Time::Span? = nil, expires_at : Time? = nil, purpose : String = "") : String
          raise CQL::Error.new("#{self.class}#signed_id needs a saved record") if _cql_key.nil?
          raise ArgumentError.new("#{self.class}#signed_id takes expires_in or expires_at, not both") if expires_in && expires_at
          secret = CQL::ActiveRecord::SignedId.secret!(self.class.signed_id_secret, self.class.name)
          expiry = expires_at || expires_in.try { |span| Time.utc + span }
          payload = {
            "id"      => (key = _cql_key).is_a?(Int) ? key.to_i64 : key.to_s,
            "purpose" => purpose,
            "exp"     => expiry.try(&.to_unix_ms),
          }.to_json
          CQL::ActiveRecord::SignedId.sign(payload, secret, self.class.cql_signed_id_scope)
        end

        # The record *token* names, or nil when the token was not signed with this model's secret, names another
        # table or *purpose*, has expired, or its record is gone. Raises `CQL::Error` when no secret is configured.
        def self.find_signed(token : String, purpose : String = "") : self?
          cql_signed_key(token, purpose).try { |key| find?(key) }
        end

        # As `find_signed`, raising `CQL::InvalidSignature` for a token it would refuse, and as `find!` when the
        # record is gone.
        def self.find_signed!(token : String, purpose : String = "") : self
          key = cql_signed_key(token, purpose)
          raise CQL::InvalidSignature.new("#{name}: the signed id is invalid, expired, or for another purpose") if key.nil?
          find!(key)
        end

        # :nodoc:
        def self.cql_signed_key(token : String, purpose : String)
          secret = CQL::ActiveRecord::SignedId.secret!(signed_id_secret, name)
          payload = CQL::ActiveRecord::SignedId.verify(token, secret, cql_signed_id_scope)
          return unless payload
          document = JSON.parse(payload).as_h? rescue nil
          return unless document
          return unless document["purpose"]?.try(&.as_s?) == purpose
          if expiry = document["exp"]?.try(&.as_i64?)
            return if Time.utc.to_unix_ms >= expiry
          end
          cql_signed_key_value(document["id"]?)
        end

        # :nodoc:
        def self.cql_signed_key_value(value : JSON::Any?)
          \{% begin %}
            \{% key_type = ([@type] + @type.ancestors).reject(&.module?).map(&.constant(:CQL_PRIMARY_KEY_TYPE)).find { |kind| kind }.resolve %}
            \{% if key_type < Int %}
              value.try(&.as_i64?).try { |number| \{{ key_type }}.new(number) rescue nil }
            \{% elsif key_type == UUID %}
              value.try(&.as_s?).try { |text| UUID.new(text) rescue nil }
            \{% else %}
              value.try(&.as_s?)
            \{% end %}
          \{% end %}
        end
      end
    end
  end
end
