require "../errors"

module CQL::Postgres::Auth
  # A password method the server may ask for, named as in `pg_hba.conf`.
  enum Method
    Cleartext
    MD5
    ScramSha256

    def label : String
      case self
      in Cleartext   then "cleartext"
      in MD5         then "md5"
      in ScramSha256 then "scram-sha-256"
      end
    end

    def self.named(name : String) : Method
      values.find { |method| method.label == name } ||
        raise ArgumentError.new("auth_methods names #{name.inspect}; use #{values.map(&.label).join(", ")}")
    end
  end

  # The methods the client agrees to answer (`auth_methods=scram-sha-256,md5`). A server, or someone in its
  # place, that asks for another one is refused before any credential is sent.
  struct Methods
    def self.all : Methods
      new(Method.values)
    end

    def self.parse(value : String?) : Methods
      return all unless value
      names = value.split(',').map(&.strip)
      raise ArgumentError.new("auth_methods is empty; name at least one of #{all}") if names.all?(&.empty?)
      new(names.map { |name| Method.named(name) })
    end

    def initialize(@allowed : Array(Method))
    end

    def allows?(method : Method) : Bool
      @allowed.includes?(method)
    end

    def require!(method : Method) : Nil
      return if allows?(method)
      raise AuthenticationError.new("the server asked for #{method.label} authentication, which auth_methods (#{self}) does not allow")
    end

    def to_s(io : IO) : Nil
      @allowed.join(io, ", ", &.label.to_s(io))
    end
  end
end
