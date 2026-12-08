require "./cache_interface"
require "json"

module CQL
  module Cache
    # In-memory cache implementation with advanced features
    class MemoryCache < CacheInterface
      # Cache entry with metadata
      private class CacheEntry
        property value : String
        property expires_at : Int64?
        property created_at : Int64
        property tags : Array(String)
        property access_count : Int32

        def initialize(@value : String, ttl : Time::Span?, @tags = [] of String)
          @created_at = Time.utc.to_unix_ms
          @expires_at = ttl ? @created_at + (ttl.total_milliseconds.to_i64) : nil
          @access_count = 0
        end

        def expired? : Bool
          if expires_at = @expires_at
            Time.utc.to_unix_ms > expires_at
          else
            false
          end
        end

        def touch : Nil
          @access_count += 1
        end
      end

      # Kept in access order, least recently used first: a Hash iterates in insertion order, so
      # re-inserting an entry on access makes eviction a `shift`.
      @entries = {} of String => CacheEntry
      @tag_index = {} of String => Set(String)
      @version_store = {} of String => Int64
      @mutex = CQL::Compat::Mutex.new
      @max_size : Int32?
      @stats = {
        "hits"      => 0_i64,
        "misses"    => 0_i64,
        "sets"      => 0_i64,
        "deletes"   => 0_i64,
        "evictions" => 0_i64,
      }

      def initialize(@max_size : Int32? = nil)
      end

      # Basic cache operations
      def get(key : String) : String?
        @mutex.synchronize do
          if entry = @entries[key]?
            if entry.expired?
              remove_entry(key)
              @stats["misses"] += 1
              return
            end

            entry.touch
            mark_used(key, entry) if @max_size
            @stats["hits"] += 1
            entry.value
          else
            @stats["misses"] += 1
            nil
          end
        end
      end

      # Stores *value* as the most recently used entry. A value that replaces another starts without
      # tags: the tags described the old value.
      def set(key : String, value : String, ttl : Time::Span? = nil) : Bool
        @mutex.synchronize do
          remove_entry(key)
          if (max_size = @max_size) && @entries.size >= max_size
            evict_lru
          end
          @entries[key] = CacheEntry.new(value, ttl)
          @stats["sets"] += 1
          true
        end
      end

      def delete(key : String) : Bool
        @mutex.synchronize do
          next false unless remove_entry(key)
          @stats["deletes"] += 1
          true
        end
      end

      def exists?(key : String) : Bool
        @mutex.synchronize do
          if entry = @entries[key]?
            if entry.expired?
              remove_entry(key)
              false
            else
              true
            end
          else
            false
          end
        end
      end

      def clear : Bool
        @mutex.synchronize do
          @entries.clear
          @tag_index.clear
          @version_store.clear
          @stats = {
            "hits"      => 0_i64,
            "misses"    => 0_i64,
            "sets"      => 0_i64,
            "deletes"   => 0_i64,
            "evictions" => 0_i64,
          }
          true
        end
      end

      # Batch operations
      def get_multi(keys : Array(String)) : Hash(String, String?)
        result = {} of String => String?
        keys.each do |key|
          result[key] = get(key)
        end
        result
      end

      def set_multi(data : Hash(String, String), ttl : Time::Span? = nil) : Bool
        data.each do |key, value|
          return false unless set(key, value, ttl)
        end
        true
      end

      def delete_multi(keys : Array(String)) : Int32
        count = 0
        keys.each do |key|
          count += 1 if delete(key)
        end
        count
      end

      # Tag-based operations
      def tag_cache(key : String, tags : Array(String)) : Bool
        @mutex.synchronize do
          if entry = @entries[key]?
            tags.each do |tag|
              entry.tags << tag unless entry.tags.includes?(tag)
              (@tag_index[tag] ||= Set(String).new) << key
            end
            true
          else
            false
          end
        end
      end

      def invalidate_tags(tags : Array(String)) : Int32
        @mutex.synchronize do
          count = 0
          tags.each do |tag|
            @tag_index.delete(tag).try &.each { |key| count += 1 if remove_entry(key) }
          end
          @stats["deletes"] += count
          count
        end
      end

      # Version-based operations
      def get_version(key : String) : Int64?
        @mutex.synchronize do
          @version_store[key]?
        end
      end

      def increment_version(key : String) : Int64
        @mutex.synchronize do
          @version_store[key] = (@version_store[key]? || 0_i64) + 1_i64
        end
      end

      # Statistics and monitoring
      def stats : Hash(String, String | Int32 | Int64 | Float64)
        @mutex.synchronize do
          memory_usage = @entries.values.sum(&.value.bytesize)
          hit_rate = @stats["hits"] + @stats["misses"] > 0 ? (@stats["hits"].to_f / (@stats["hits"] + @stats["misses"]).to_f * 100.0) : 0.0

          {
            "type"               => "memory",
            "size"               => @entries.size,
            "max_size"           => @max_size || -1,
            "memory_usage_bytes" => memory_usage,
            "hits"               => @stats["hits"],
            "misses"             => @stats["misses"],
            "hit_rate_percent"   => hit_rate,
            "sets"               => @stats["sets"],
            "deletes"            => @stats["deletes"],
            "evictions"          => @stats["evictions"],
            "tags_count"         => @tag_index.size,
            "versions_count"     => @version_store.size,
          }
        end
      end

      def size : Int32
        cleanup_expired
        @mutex.synchronize do
          @entries.size
        end
      end

      # Maintenance operations
      def cleanup_expired : Int32
        @mutex.synchronize do
          expired_keys = [] of String
          @entries.each do |key, entry|
            expired_keys << key if entry.expired?
          end

          expired_keys.each do |key|
            remove_entry(key)
          end

          expired_keys.size
        end
      end

      # Removes the entry and its place in the tag index; false when there was none.
      private def remove_entry(key : String) : Bool
        entry = @entries.delete(key)
        return false unless entry
        entry.tags.each do |tag|
          next unless keys = @tag_index[tag]?
          keys.delete(key)
          @tag_index.delete(tag) if keys.empty?
        end
        true
      end

      # Moves the entry to the most recently used end.
      private def mark_used(key : String, entry : CacheEntry) : Nil
        @entries.delete(key)
        @entries[key] = entry
      end

      private def evict_lru : Nil
        return unless oldest = @entries.first_key?
        remove_entry(oldest)
        @stats["evictions"] += 1
      end
    end
  end
end
