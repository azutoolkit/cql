require "./cache_interface"

module CQL
  module Cache
    # Base interface for cache invalidation strategies
    abstract class InvalidationStrategy
      abstract def should_invalidate?(key : String, metadata : Hash(String, String)) : Bool
      abstract def generate_metadata(key : String) : Hash(String, String)
    end

    # Timestamp-based invalidation strategy
    # Invalidates cache entries based on their age
    class TimestampInvalidation < InvalidationStrategy
      @max_age : Time::Span

      def initialize(@max_age = 1.hour)
      end

      def should_invalidate?(key : String, metadata : Hash(String, String)) : Bool
        return true unless timestamp_str = metadata["timestamp"]?

        begin
          timestamp = Time.parse_rfc3339(timestamp_str)
          Time.utc - timestamp > @max_age
        rescue Time::Format::Error
          true # Invalidate if timestamp is malformed
        end
      end

      def generate_metadata(key : String) : Hash(String, String)
        {"timestamp" => Time.utc.to_rfc3339(fraction_digits: 9)}
      end
    end

    # Version-based invalidation strategy
    # Uses version numbers to invalidate cache entries
    class VersionInvalidation < InvalidationStrategy
      @version_store = {} of String => Int64
      @mutex = CQL::Compat::Mutex.new

      def should_invalidate?(key : String, metadata : Hash(String, String)) : Bool
        return true unless cached_version_str = metadata["version"]?

        begin
          cached_version = cached_version_str.to_i64
          current_version = get_current_version(key)
          cached_version < current_version
        rescue ArgumentError
          true # Invalidate if version is malformed
        end
      end

      def generate_metadata(key : String) : Hash(String, String)
        version = get_current_version(key)
        {"version" => version.to_s}
      end

      def increment_version(key : String) : Int64
        @mutex.synchronize do
          @version_store[key] = (@version_store[key]? || 0_i64) + 1_i64
        end
      end

      def get_current_version(key : String) : Int64
        @mutex.synchronize do
          @version_store[key]? || 0_i64
        end
      end

      def reset_version(key : String) : Nil
        @mutex.synchronize do
          @version_store.delete(key)
        end
      end
    end

    # Transaction-aware invalidation strategy
    # Defers invalidation until after transaction commits. What is marked belongs to the fiber that
    # marked it, so one request's commit or rollback never flushes or drops another's.
    class TransactionAwareInvalidation < InvalidationStrategy
      private record Pending, keys : Set(String) = Set(String).new, tags : Set(String) = Set(String).new

      @pending = {} of Fiber => Pending
      @mutex = CQL::Compat::Mutex.new
      @base_strategy : InvalidationStrategy

      def initialize(@base_strategy : InvalidationStrategy)
      end

      # Mark keys for invalidation after transaction commits
      def mark_for_invalidation(keys : Array(String))
        @mutex.synchronize { pending.keys.concat(keys) }
      end

      def mark_for_invalidation(key : String)
        mark_for_invalidation([key])
      end

      # Mark tags for invalidation after transaction commits
      def mark_tags_for_invalidation(tags : Array(String))
        @mutex.synchronize { pending.tags.concat(tags) }
      end

      # Runs the block, then executes what it marked; when the block raises or is left with `break`
      # or `return`, drops what it marked instead. Wrap the transaction with it:
      # `deferred.around(store) { AppDB.transaction { ... } }`. Calls on one fiber share their marks,
      # so a nested call flushes or drops the outer one's too.
      def around(cache : CacheInterface, &)
        yield.tap { execute_pending_invalidations(cache) }
      ensure
        clear_pending_invalidations # nothing is left after a normal return
      end

      # Execute this fiber's pending invalidations (called after transaction commit)
      def execute_pending_invalidations(cache : CacheInterface)
        marked = take_pending
        return unless marked
        cache.delete_multi(marked.keys.to_a) unless marked.keys.empty?
        cache.invalidate_tags(marked.tags.to_a) unless marked.tags.empty?
        Log.debug { "Transaction-aware invalidation: invalidated #{marked.keys.size} keys and #{marked.tags.size} tags" }
      end

      # Clear this fiber's pending invalidations (called on transaction rollback)
      def clear_pending_invalidations
        take_pending
      end

      # Check if the base strategy would invalidate
      def should_invalidate?(key : String, metadata : Hash(String, String)) : Bool
        @base_strategy.should_invalidate?(key, metadata)
      end

      def generate_metadata(key : String) : Hash(String, String)
        @base_strategy.generate_metadata(key)
      end

      # Called with the mutex held. A fiber that ended without flushing or clearing loses its marks
      # when the next fiber starts marking.
      private def pending : Pending
        @pending.fetch(Fiber.current) do
          @pending.reject! { |fiber, _| fiber.dead? }
          @pending[Fiber.current] = Pending.new
        end
      end

      private def take_pending : Pending?
        @mutex.synchronize { @pending.delete(Fiber.current) }
      end
    end
  end
end
