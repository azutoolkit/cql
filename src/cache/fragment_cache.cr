require "./cache_interface"
require "./invalidation_strategies"
require "./cache"
require "./key_signature"
require "digest/md5"
require "json"
require "db"

module CQL
  module Cache
    # Fragment caching for arbitrary parts of queries or result sets
    # Provides flexible caching with custom key generation and tag support
    class FragmentCache
      @cache : CacheInterface
      @strategy : InvalidationStrategy
      @config : CacheConfig

      def initialize(@cache : CacheInterface, @strategy : InvalidationStrategy, @config : CacheConfig = CacheConfig.new)
      end

      # Cache a fragment with automatic key generation
      def cache_fragment(fragment_name : String,
                         params : Hash(String, DB::Any) = {} of String => DB::Any,
                         tags : Array(String) = [] of String,
                         ttl : Time::Span? = nil,
                         &block : -> String) : String?
        cache_key = generate_fragment_key(fragment_name, params)
        cache_with_key(cache_key, tags, ttl || @config.default_ttl, &block)
      end

      # Cache with explicit key
      def cache_with_key(cache_key : String,
                         tags : Array(String) = [] of String,
                         ttl : Time::Span = @config.default_ttl,
                         &block : -> String) : String?
        # Check if already cached and valid
        if cached_value = get_cached(cache_key)
          return cached_value
        end

        # Execute the block and cache the result
        result = block.call
        result_string = result.to_s
        set_cached(cache_key, result_string, tags, ttl)
        result_string
      end

      # Get a cached fragment
      def get_fragment(fragment_name : String,
                       params : Hash(String, DB::Any) = {} of String => DB::Any) : String?
        cache_key = generate_fragment_key(fragment_name, params)
        get_cached(cache_key)
      end

      # Check if a fragment is cached
      def fragment_cached?(fragment_name : String,
                           params : Hash(String, DB::Any) = {} of String => DB::Any) : Bool
        cache_key = generate_fragment_key(fragment_name, params)
        cached?(cache_key)
      end

      # Delete a specific fragment
      def delete_fragment(fragment_name : String,
                          params : Hash(String, DB::Any) = {} of String => DB::Any) : Bool
        cache_key = generate_fragment_key(fragment_name, params)
        @cache.delete(cache_key)
      end

      # Invalidate fragments by tags
      def invalidate_tags(tags : Array(String)) : Int32
        @cache.invalidate_tags(tags)
      end

      # Generate cache key with consistent hashing
      def generate_fragment_key(fragment_name : String,
                                params : Hash(String, DB::Any) = {} of String => DB::Any) : String
        key_parts = [@config.key_prefix, "fragment", fragment_name]

        unless params.empty?
          key_parts << Digest::MD5.hexdigest(KeySignature.of(params))
        end

        key_parts.join(":")
      end

      # Query fragment caching for database results
      def cache_query(sql : String,
                      query_params : Array(DB::Any) = [] of DB::Any,
                      cache_tags : Array(String) = [] of String,
                      ttl : Time::Span = @config.default_ttl,
                      &)
        # Generate key from SQL and parameters
        cache_key = generate_query_key(sql, query_params)

        if cached_json = get_cached(cache_key)
          begin
            parsed_result = JSON.parse(cached_json).as_a.map do |item|
              item.as_h.transform_values { |v| Cache.cached_db_value(v) }
            end
            return parsed_result
          rescue JSON::ParseException
            # If cached data is malformed, fall through to execute query
          end
        end

        # Execute query and cache result
        result = yield
        result_json = result.to_json
        set_cached(cache_key, result_json, cache_tags, ttl)
        result
      end

      # Generate cache key for SQL queries
      def generate_query_key(sql : String, params : Array(DB::Any) = [] of DB::Any) : String
        "#{@config.key_prefix}:query:#{Digest::MD5.hexdigest(KeySignature.of(sql, params))}"
      end

      # Statistics about fragment cache usage
      def stats : Hash(String, String | Int32 | Int64 | Float64)
        base_stats = @cache.stats
        base_stats.merge({
          "fragment_cache_enabled" => "true",
          "invalidation_strategy"  => @strategy.class.name.split("::").last,
        })
      end

      # The stored value, unless the strategy says the entry is out of date; a stale entry is removed.
      private def get_cached(cache_key : String) : String?
        stored = @cache.get(cache_key)
        return unless stored
        entry = Entry.parse?(stored)
        return entry.value if entry && !@strategy.should_invalidate?(cache_key, entry.metadata)
        @cache.delete(cache_key)
        nil
      end

      private def set_cached(cache_key : String, value : String, tags : Array(String), ttl : Time::Span) : Bool
        result = @cache.set(cache_key, Entry.new(value, @strategy.generate_metadata(cache_key)).to_json, ttl)
        @cache.tag_cache(cache_key, tags) unless tags.empty?
        result
      end

      private def cached?(cache_key : String) : Bool
        !get_cached(cache_key).nil?
      end

      # A fragment as stored: its value with what the strategy recorded when it was written.
      private struct Entry
        include JSON::Serializable

        getter value : String
        getter metadata : Hash(String, String)

        def initialize(@value : String, @metadata : Hash(String, String))
        end

        # nil for anything that is not an entry, such as a value written by an earlier version.
        def self.parse?(stored : String) : Entry?
          from_json(stored)
        rescue JSON::ParseException
          nil
        end
      end
    end

    # Cache key builder for complex scenarios
    class CacheKeyBuilder
      @components : Array(String) = [] of String
      @params : Hash(String, DB::Any) = {} of String => DB::Any
      @prefix : String

      def initialize(@prefix = "cql")
      end

      # Add a component to the cache key
      def add_component(component : String) : self
        @components << component
        self
      end

      # Add a parameter that will be hashed into the key
      def add_param(key : String, value : DB::Any) : self
        @params[key] = value
        self
      end

      # Build the final cache key
      def build : String
        key_parts = [@prefix] + @components

        unless @params.empty?
          key_parts << Digest::MD5.hexdigest(KeySignature.of(@params))
        end

        key_parts.join(":")
      end

      # Reset the builder for reuse
      def reset : self
        @components.clear
        @params.clear
        self
      end
    end
  end
end
