require "uri"
require "./errors"
require "./protocol_version"
require "./auth/methods"

module CQL::Postgres
  enum SSLMode
    Disable
    Prefer
    Require
    VerifyFull

    def self.parse_mode(text : String) : SSLMode
      case text
      when "disable"     then Disable
      when "prefer"      then Prefer
      when "require"     then Require
      when "verify-full" then VerifyFull
      else                    raise ArgumentError.new("unsupported sslmode #{text.inspect} (use disable, prefer, require or verify-full)")
      end
    end
  end

  # Everything needed to open a connection. The password never appears in
  # `inspect`, `to_s` or error messages.
  #
  # Query-string keys other than the ones listed here are sent to the server as
  # startup parameters (`?search_path=app`). `user`, `database`,
  # `client_encoding` and `replication` cannot be set that way, and libpq-only
  # options the driver does not honour are rejected instead of ignored, so a
  # typo can never silently weaken a connection. crystal-db's pool keys, which
  # `CQL.configure` adds, are read too: `max_pool_size` and `initial_pool_size`
  # as `pool_size` and `pool_min_size`, and the rest are ignored.
  #
  # `sslmode=prefer` and `require` encrypt without verifying the server, like
  # libpq, so `sslrootcert` is only accepted with `verify-full`, where it adds a
  # CA to the system trust store (Crystal's TLS context cannot drop the system
  # roots). Query values are percent-decoded only; `+` stays a plus.
  class Config
    SCHEMES              = {"postgres", "postgresql", "cockroachdb"}
    POOL_OPTION_KEYS     = {"pool_size", "pool_min_size", "checkout_timeout", "health_check_after", "max_queries", "max_idle_lifetime", "pool_reset", "connect_failure_threshold", "connect_retry_delay"}
    DRIVER_OPTION_KEYS   = POOL_OPTION_KEYS + {"min_protocol_version", "max_protocol_version", "binary_params"}
    RESERVED_PARAMETERS  = {"user", "database", "dbname", "password", "hostaddr", "client_encoding", "replication"}
    UNSUPPORTED_LIBPQ    = {"sslcrl", "sslcompression", "sslsni", "sslpassword", "channel_binding", "require_auth", "target_session_attrs", "passfile", "service", "gssencmode", "krbsrvname"}
    DEFAULT_CONNECT_WAIT = 10.0

    # Accepted for configuration written for the `pg` shard or crystal-db's pool (`CQL.configure` emits both):
    # this driver's pool has no idle cap, connect retries or unprepared mode.
    COMPAT_IGNORED_KEYS = {"max_idle_pool_size", "retry_attempts", "retry_delay", "prepared_statements", "prepared_statements_cache"}
    # crystal-db pool keys with an equivalent here; the native key wins when the URL names both.
    CRYSTAL_DB_POOL_KEYS = {"max_pool_size" => "pool_size", "initial_pool_size" => "pool_min_size"}

    getter host : String
    getter port : Int32
    getter user : String
    getter database : String
    getter ssl_mode : SSLMode
    getter ssl_root_cert : String?
    # The client certificate (chain) and its unencrypted key, PEM files presented when the server asks; both or neither.
    getter ssl_cert : String?
    getter ssl_key : String?
    # How long each step of connecting and starting up may block (TCP connect,
    # TLS, every server reply), not a total deadline; nil waits indefinitely.
    getter connect_timeout : Time::Span?
    # The deadline of every statement that passes no `timeout:` of its own; nil (the default) waits indefinitely.
    getter query_timeout : Time::Span?
    getter application_name : String
    getter statement_cache_size : Int32
    getter startup_options : Hash(String, String)
    getter driver_options : Hash(String, String)
    # The password methods the client answers; every one it knows unless the URL's `auth_methods` narrows them.
    getter auth_methods : Auth::Methods
    # The URL said `cockroachdb://`.
    getter? cockroachdb : Bool
    protected getter password : String?

    # The protocol versions this connection may use. It asks for the newest and
    # settles for what the server offers, unless that is older than the minimum.
    def min_protocol_version : ProtocolVersion
      ProtocolVersion.parse(driver_options["min_protocol_version"]? || "3.0")
    end

    # Send bind parameters in PostgreSQL's binary format where the server's
    # parameter type has one (off by default; see the README).
    def binary_params? : Bool
      case value = driver_options["binary_params"]?
      when nil, "false", "off", "0" then false
      when "true", "on", "1"        then true
      else                               raise ArgumentError.new("binary_params must be true or false, got #{value.inspect}")
      end
    end

    private def check_binary_params : Nil
      binary_params?
    end

    private def check_client_certificate : Nil
      certificate, key = ssl_cert, ssl_key
      return unless certificate || key
      raise ArgumentError.new("sslcert and sslkey must be set together") unless certificate && key
      {"sslcert" => certificate, "sslkey" => key}.each do |option, path|
        raise ArgumentError.new("#{option} #{path} is not a readable file") unless File.file?(path) && File::Info.readable?(path)
      end
      warn_if_key_exposed(key)
    end

    @@exposed_keys_warned = Set(String).new
    @@exposed_keys_lock = CQL::Compat::Mutex.new

    # libpq refuses a key open to group or others (a root-owned key may be group-readable); CQL warns instead, once
    # per path, as secret mounts (Kubernetes) are often root-owned 0644. A key that vanished since it was checked
    # is left to the TLS handshake to report: a warning never fails a connect.
    private def warn_if_key_exposed(path : String) : Nil
      {% if flag?(:unix) %}
        info = File.info?(path) || return
        mode = info.permissions.value
        return if mode & (info.owner_id == "0" ? 0o037 : 0o077) == 0
        return unless @@exposed_keys_lock.synchronize { @@exposed_keys_warned.add?(path) }
        Session::Log.warn { "sslkey #{path} has mode #{"%04o" % mode}, open to group or others: libpq would refuse it (chmod 600)" }
      {% end %}
    end

    def max_protocol_version : ProtocolVersion
      ProtocolVersion.parse(driver_options["max_protocol_version"]? || "latest")
    end

    def initialize(@host = "localhost", @port = 5432, @user = "postgres", @password = nil, database : String? = nil,
                   @ssl_mode = SSLMode::Prefer, @ssl_root_cert = nil, @connect_timeout = DEFAULT_CONNECT_WAIT.seconds,
                   @application_name = "cql", @statement_cache_size = 256,
                   @startup_options = {} of String => String, @driver_options = {} of String => String, @cockroachdb = false,
                   @query_timeout = nil, @ssl_cert = nil, @ssl_key = nil, @auth_methods = Auth::Methods.all)
      check_binary_params
      check_client_certificate
      raise ArgumentError.new("min_protocol_version #{min_protocol_version} is newer than max_protocol_version #{max_protocol_version}") if min_protocol_version > max_protocol_version
      @database = database || @user
    end

    # Parses `postgres://user:pass@host:5432/db?sslmode=require&application_name=app`.
    # A host starting with `/` (percent-encoded in the authority, or given as
    # `?host=`) is the directory of a Unix socket.
    def self.parse(url : String) : Config
      location, user, password = split_userinfo(url)
      from_uri(URI.parse(location), user, password)
    end

    # For callers that only hold a parsed URI (crystal-db's driver interface).
    # `URI.parse` has already decoded the user info, and reads `+` as a space,
    # so write a literal plus as `%2B`. Query keys in *ignoring* belong to the
    # caller and are not read as settings; `COMPAT_IGNORED_KEYS` are always dropped.
    def self.from_uri(uri : URI, user : String? = uri.user.presence, password : String? = uri.password, ignoring : Enumerable(String) = [] of String) : Config
      raise ArgumentError.new("expected a postgres:// URL, got scheme #{uri.scheme.inspect}") unless SCHEMES.includes?(uri.scheme)
      # URI.parse ends the user info at the first '@', leaving the rest of a password with an unencoded '@' in the host
      # (a socket directory, which starts with '/', may hold an '@' of its own).
      if uri.user && uri.host.try { |host| host.includes?('@') && !host.starts_with?('/') }
        raise ArgumentError.new("the URL's host holds an '@': write an '@' in the password as %40")
      end
      params = query_parameters(uri.query)
      ignoring.each { |key| params.delete(key) }
      COMPAT_IGNORED_KEYS.each { |key| params.delete(key) }
      CRYSTAL_DB_POOL_KEYS.each { |crystal_db_key, key| pop(params, crystal_db_key).try { |value| params[key] ||= value } }
      driver_options = DRIVER_OPTION_KEYS.each_with_object({} of String => String) do |key, options|
        pop(params, key).try { |value| options[key] = value }
      end
      ssl_mode = SSLMode.parse_mode(pop(params, "sslmode") || "prefer")
      ssl_root_cert = pop(params, "sslrootcert")
      raise ArgumentError.new("sslrootcert needs sslmode=verify-full; other modes do not verify the server") if ssl_root_cert && !ssl_mode.verify_full?
      driver_options["max_protocol_version"] ||= "3.0" if uri.scheme == "cockroachdb"
      auth_methods = Auth::Methods.parse(pop(params, "auth_methods"))
      new(
        host: pop(params, "host") || uri.hostname.presence.try { |host| URI.decode(host) } || ENV["PGHOST"]? || "localhost",
        port: number(pop(params, "port"), "port") || uri.port || ENV["PGPORT"]?.try(&.to_i?) || 5432,
        user: user || ENV["PGUSER"]? || "postgres",
        password: password || ENV["PGPASSWORD"]?,
        database: uri.path.lstrip('/').presence.try { |name| URI.decode(name) },
        ssl_mode: ssl_mode,
        ssl_root_cert: ssl_root_cert,
        ssl_cert: pop(params, "sslcert").presence,
        ssl_key: pop(params, "sslkey").presence,
        connect_timeout: timeout(pop(params, "connect_timeout")),
        query_timeout: positive_seconds(pop(params, "query_timeout"), "query_timeout"),
        application_name: pop(params, "application_name") || "cql",
        statement_cache_size: number(pop(params, "statement_cache_size"), "statement_cache_size") || 256,
        startup_options: startup_options(params),
        driver_options: driver_options,
        cockroachdb: uri.scheme == "cockroachdb",
        auth_methods: auth_methods
      )
    end

    # URI.parse reads `+` in the user info as a space (form encoding) and ends it at the first '@'; in a URL `+` is a
    # literal plus, and an unencoded '@' of a password must not reach the host. So the user info ends at the
    # authority's last '@' and is percent-decoded here; the URL comes back without it.
    private def self.split_userinfo(url : String) : {String, String?, String?}
      scheme, separator, rest = url.partition("://")
      return {url, nil, nil} unless scheme.matches?(/\A[a-z][a-z0-9+.\-]*\z/i) && (at = rest[/\A[^\/?#]*/].rindex('@'))
      user, colon, password = rest[0, at].partition(':')
      {"#{scheme}#{separator}#{rest[at + 1..]}", URI.decode(user).presence, colon.empty? ? nil : URI.decode(password)}
    end

    private def self.query_parameters(query : String?) : Hash(String, String)
      (query || "").split('&', remove_empty: true).to_h do |pair|
        name, _, value = pair.partition('=')
        {URI.decode(name), URI.decode(value)}
      end
    end

    private def self.pop(params : Hash(String, String), name : String) : String?
      params.delete(name)
    end

    def self.number(text : String?, name : String) : Int32?
      text.try { |value| value.to_i? || raise ArgumentError.new("#{name} must be a whole number, got #{value.inspect}") }
    end

    # A positive or zero count of seconds (at most a year), or nil when absent.
    def self.seconds(text : String?, name : String) : Time::Span?
      text.try { |value| value.to_f?.try { |number| number.seconds if number.finite? && 0 <= number <= 31_536_000 } || raise ArgumentError.new("#{name} must be a number of seconds up to a year, got #{value.inspect}") }
    end

    # A whole number that may not fit in 32 bits, or nil when absent.
    def self.whole(text : String?, name : String) : Int64?
      text.try { |value| value.to_i64? || raise ArgumentError.new("#{name} must be a whole number, got #{value.inspect}") }
    end

    # Like `seconds`, but zero is refused: unlike `connect_timeout`, it does not mean "no deadline".
    private def self.positive_seconds(text : String?, name : String) : Time::Span?
      return unless text
      span = text.to_f?.try { |number| number.seconds if number.finite? && number <= 31_536_000 }
      span.try(&.positive?) ? span : raise ArgumentError.new("#{name} must be a positive number of seconds up to a year, got #{text.inspect}")
    end

    private def self.timeout(text : String?) : Time::Span?
      seconds = text.try { |value| value.to_f?.try { |number| number if number.finite? } || raise ArgumentError.new("connect_timeout must be a number of seconds, got #{value.inspect}") } || DEFAULT_CONNECT_WAIT
      seconds.positive? ? seconds.seconds : nil
    end

    private def self.startup_options(params : Hash(String, String)) : Hash(String, String)
      params.tap do |options|
        options.each_key do |key|
          raise ArgumentError.new("#{key} cannot be set through the URL query") if RESERVED_PARAMETERS.includes?(key)
          raise ArgumentError.new("the #{key} option is not supported by this driver") if UNSUPPORTED_LIBPQ.includes?(key) || key.starts_with?("ssl")
        end
      end
    end

    # Where the connection goes, for error messages; an IPv6 host is bracketed so its port reads apart from it.
    def address : String
      return socket_path if unix_socket?
      host.includes?(':') ? "[#{host}]:#{port}" : "#{host}:#{port}"
    end

    def unix_socket? : Bool
      host.starts_with?('/')
    end

    def socket_path : String
      File.join(host, ".s.PGSQL.#{port}")
    end

    def password_for_authentication : String
      @password || raise AuthenticationError.new("the server requested a password but none was configured")
    end

    def startup_parameters : Hash(String, String)
      startup_options.merge({"user" => user, "database" => database, "client_encoding" => "UTF8", "application_name" => application_name})
    end

    def to_s(io : IO) : Nil
      io << "postgres://" << user << '@' << host << ':' << port << '/' << database
    end

    def inspect(io : IO) : Nil
      io << "#<CQL::Postgres::Config " << self << '>'
    end
  end
end
