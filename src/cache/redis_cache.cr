require "./cache_interface"
require "redis"
require "json"

module CQL
  module Cache
    # Redis cache implementation with advanced features
    class RedisCache < CacheInterface
      @redis : Redis::PooledClient
      @key_prefix : String
      @stats = {
        "hits"      => 0_i64,
        "misses"    => 0_i64,
        "sets"      => 0_i64,
        "deletes"   => 0_i64,
        "evictions" => 0_i64,
      }
      @mutex = CQL::Compat::Mutex.new

      # Configuration for Redis connection
      class Config
        property url : String = "redis://localhost:6379/0"
        property key_prefix : String = "cql"
        property connection_pool_size : Int32 = 25
        property connection_timeout : Time::Span = 5.seconds
        property command_timeout : Time::Span = 5.seconds
        property reconnect_attempts : Int32 = 3

        def initialize(@url = "redis://localhost:6379/0", @key_prefix = "cql",
                       @connection_pool_size = 25, @connection_timeout = 5.seconds,
                       @command_timeout = 5.seconds, @reconnect_attempts = 3)
        end
      end

      def initialize(config : Config = Config.new)
        @key_prefix = config.key_prefix
        @redis = Redis::PooledClient.new(
          url: config.url,
          pool_size: config.connection_pool_size,
          pool_timeout: config.connection_timeout.total_seconds,
          command_timeout: config.command_timeout,
          reconnect: config.reconnect_attempts > 0
        )
      end

      def initialize(url : String, key_prefix : String = "cql")
        config = Config.new(url: url, key_prefix: key_prefix)
        initialize(config)
      end

      # Basic cache operations
      def get(key : String) : String?
        prefixed_key = prefixed_key(key)
        @mutex.synchronize do
          @stats["hits"] += 1 # Will be corrected if it's a miss
        end

        begin
          result = @redis.get(prefixed_key)
          if result.nil?
            @mutex.synchronize do
              @stats["hits"] -= 1
              @stats["misses"] += 1
            end
          end
          result
        rescue Redis::Error
          @mutex.synchronize do
            @stats["hits"] -= 1
            @stats["misses"] += 1
          end
          nil
        end
      end

      def set(key : String, value : String, ttl : Time::Span? = nil) : Bool
        prefixed_key = prefixed_key(key)
        @mutex.synchronize do
          @stats["sets"] += 1
        end

        begin
          # Milliseconds, so sub-second TTLs keep; PX must be at least 1
          lifetime = ttl ? Math.max(ttl.total_milliseconds.ceil.to_i64, 1_i64).to_s : ""
          @redis.eval(SET_SCRIPT, [prefixed_key, "#{prefixed_key}:tags"], [value, lifetime, "#{@key_prefix}:tag:"])
          true
        rescue Redis::Error
          false
        end
      end

      # Stores ARGV[1] at KEYS[1] for ARGV[2] milliseconds (for good when empty) and, in the same step,
      # drops the tags of the value it replaces (KEYS[2], and the tag sets under ARGV[3]): a tag of the
      # old value must not invalidate the new one. The tag sets are named inside the script, so it needs a
      # single Redis (no Cluster), like `invalidate_tags`.
      private SET_SCRIPT = <<-LUA
        for _, tag in ipairs(redis.call('SMEMBERS', KEYS[2])) do
          redis.call('SREM', ARGV[3] .. tag, KEYS[1])
        end
        redis.call('DEL', KEYS[2])
        if ARGV[2] == '' then
          redis.call('SET', KEYS[1], ARGV[1])
        else
          redis.call('SET', KEYS[1], ARGV[1], 'PX', ARGV[2])
        end
        return 1
        LUA

      def delete(key : String) : Bool
        prefixed_key = prefixed_key(key)
        @mutex.synchronize do
          @stats["deletes"] += 1
        end

        begin
          result = @redis.del(prefixed_key)
          result > 0
        rescue Redis::Error
          false
        end
      end

      def exists?(key : String) : Bool
        prefixed_key = prefixed_key(key)
        begin
          @redis.exists(prefixed_key) > 0
        rescue Redis::Error
          false
        end
      end

      def clear : Bool
        each_key_batch { |keys| @redis.del(keys) }
        true
      rescue Redis::Error
        false
      end

      # Batch operations for efficiency
      def get_multi(keys : Array(String)) : Hash(String, String?)
        result = {} of String => String?
        return result if keys.empty?

        prefixed_keys = keys.map { |key| prefixed_key(key) }
        begin
          values = @redis.mget(prefixed_keys)
          keys.each_with_index do |original_key, index|
            redis_value = values[index]?
            result[original_key] = redis_value ? redis_value.to_s : nil
          end
        rescue Redis::Error
          # If batch operation fails, fall back to individual gets
          keys.each do |key|
            result[key] = get(key)
          end
        end
        result
      end

      # One `set` per entry, with or without a TTL: each drops the tags of the value it replaces, which MSET cannot.
      def set_multi(data : Hash(String, String), ttl : Time::Span? = nil) : Bool
        data.all? { |key, value| set(key, value, ttl) }
      end

      def delete_multi(keys : Array(String)) : Int32
        return 0 if keys.empty?

        prefixed_keys = keys.map { |key| prefixed_key(key) }
        begin
          @redis.del(prefixed_keys).to_i32
        rescue Redis::Error
          # If batch operation fails, fall back to individual deletes
          count = 0
          keys.each do |key|
            count += 1 if delete(key)
          end
          count
        end
      end

      # Tag-based invalidation support
      def tag_cache(key : String, tags : Array(String)) : Bool
        return true if tags.empty?

        prefixed_key = prefixed_key(key)
        keys = [prefixed_key, "#{prefixed_key}:tags"] + tags.map { |tag| "#{@key_prefix}:tag:#{tag}" }
        @redis.eval(TAG_SCRIPT, keys, tags) == 1
      rescue Redis::Error
        false
      end

      # Tags the entry KEYS[1] with ARGV in one step: its tag list KEYS[2] and the tag sets KEYS[3..]
      # live as long as their longest-lived member, so they expire with the entries and never before
      # one of them. An entry that does not exist is not tagged.
      private TAG_SCRIPT = <<-LUA
        local lifetime = redis.call('PTTL', KEYS[1])
        if lifetime == -2 then return 0 end
        local tag_list_ttl = redis.call('PTTL', KEYS[2])
        for index, tag in ipairs(ARGV) do
          local set = KEYS[index + 2]
          local remaining = redis.call('PTTL', set)
          redis.call('SADD', set, KEYS[1])
          if lifetime < 0 then
            if remaining >= 0 then redis.call('PERSIST', set) end
          elseif remaining == -2 or (remaining >= 0 and remaining < lifetime) then
            redis.call('PEXPIRE', set, lifetime)
          end
          redis.call('SADD', KEYS[2], tag)
        end
        if lifetime < 0 then
          if tag_list_ttl >= 0 then redis.call('PERSIST', KEYS[2]) end
        else
          redis.call('PEXPIRE', KEYS[2], lifetime)
        end
        return 1
        LUA

      # Deletes the entries of the tag set KEYS[1], takes the tag ARGV[1] off their tag lists and deletes the set, in one
      # step: an entry tagged between those would lose its tag and never be invalidated. Returns the entries deleted.
      private INVALIDATE_TAG_SCRIPT = <<-LUA
        local deleted = 0
        for _, key in ipairs(redis.call('SMEMBERS', KEYS[1])) do
          deleted = deleted + redis.call('DEL', key)
          redis.call('SREM', key .. ':tags', ARGV[1])
        end
        redis.call('DEL', KEYS[1])
        return deleted
        LUA

      def invalidate_tags(tags : Array(String)) : Int32
        return 0 if tags.empty?

        total_invalidated = 0
        begin
          tags.each do |tag|
            total_invalidated += @redis.eval(INVALIDATE_TAG_SCRIPT, ["#{@key_prefix}:tag:#{tag}"], [tag]).as(Int64).to_i
          end
        rescue Redis::Error
          # Return whatever we managed to invalidate
        end

        @mutex.synchronize do
          @stats["deletes"] += total_invalidated
        end

        total_invalidated
      end

      # Version-based invalidation support
      def get_version(key : String) : Int64?
        version_key = "#{@key_prefix}:version:#{key}"
        begin
          version_str = @redis.get(version_key)
          version_str ? version_str.to_i64? : nil
        rescue Redis::Error
          nil
        end
      end

      def increment_version(key : String) : Int64
        @redis.incr("#{@key_prefix}:version:#{key}")
      end

      # Statistics and monitoring
      def stats : Hash(String, String | Int32 | Int64 | Float64)
        counters = @mutex.synchronize { @stats.dup }
        lookups = counters["hits"] + counters["misses"]
        hit_rate = lookups > 0 ? counters["hits"].to_f / lookups.to_f * 100.0 : 0.0

        base_stats = {} of String => String | Int32 | Int64 | Float64
        base_stats["type"] = "redis"
        base_stats["hits"] = counters["hits"]
        base_stats["misses"] = counters["misses"]
        base_stats["hit_rate_percent"] = hit_rate
        base_stats["sets"] = counters["sets"]
        base_stats["deletes"] = counters["deletes"]
        base_stats["evictions"] = counters["evictions"]
        base_stats["key_prefix"] = @key_prefix
        add_server_stats(base_stats)
        base_stats
      end

      # INFO is a network round trip, so it runs outside `@mutex`.
      private def add_server_stats(base_stats : Hash(String, String | Int32 | Int64 | Float64)) : Nil
        redis_info = @redis.info
        base_stats["redis_memory_usage_bytes"] = redis_info["used_memory"]?.try(&.to_i64?) || 0_i64
        base_stats["redis_connected_clients"] = redis_info["connected_clients"]?.try(&.to_i32?) || 0
        base_stats["redis_keyspace_hits"] = redis_info["keyspace_hits"]?.try(&.to_i64?) || 0_i64
        base_stats["redis_keyspace_misses"] = redis_info["keyspace_misses"]?.try(&.to_i64?) || 0_i64
      rescue Redis::Error
        # Redis info not available, keep the basic stats
      end

      def size : Int32
        count = 0
        each_key_batch { |keys| count += keys.count { |key| !bookkeeping_key?(key) } }
        count
      rescue Redis::Error
        0
      end

      # Health check method
      def ping : Bool
        @redis.ping == "PONG"
      rescue Redis::Error
        false
      end

      # Get Redis connection info
      def connection_info : String
        "Redis connection: #{@key_prefix} prefix"
      end

      SCAN_BATCH = 500

      # Yields the keys under the prefix in batches, with SCAN: unlike KEYS it never holds the server
      # for the whole keyspace.
      private def each_key_batch(& : Array(String) ->) : Nil
        cursor = "0"
        loop do
          reply = @redis.scan(cursor, "#{literal_prefix}:*", SCAN_BATCH)
          cursor = reply[0].as(String)
          keys = reply[1].as(Array).map(&.to_s)
          yield keys unless keys.empty?
          break if cursor == "0"
        end
      end

      # The prefix as a SCAN pattern that matches only itself.
      private def literal_prefix : String
        @key_prefix.gsub(/[\\*?\[\]]/) { |special| "\\#{special}" }
      end

      # Tag sets, per-key tag lists and version counters live under the prefix beside the entries.
      private def bookkeeping_key?(key : String) : Bool
        key.includes?(":tag:") || key.includes?(":version:") || key.ends_with?(":tags")
      end

      private def prefixed_key(key : String) : String
        "#{@key_prefix}:#{key}"
      end
    end
  end
end
