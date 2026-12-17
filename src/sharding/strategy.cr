module CQL
  # How a sharded table's rows are spread over the shards of a `CQL::ShardedSource`: a strategy maps a shard key
  # value to a shard name.
  module Sharding
    # Maps a key to its shard. A strategy is used from many fibers at once: keep it immutable.
    abstract class Strategy
      # Every shard this strategy can answer, in order: what `all_shards` reads and migrations loop over.
      abstract def shards : Array(Symbol)

      # The shard that holds the rows whose key is *key*. A nil key raises `ArgumentError`: a row needs its key.
      abstract def shard_for(key : DB::Any) : Symbol

      # The shards that can hold keys from *low* to *high* (both included), or nil when the strategy cannot tell
      # (then a range of keys reads every shard).
      def shards_between(low : DB::Any, high : DB::Any) : Array(Symbol)?
      end

      protected def key!(key : DB::Any) : DB::Any
        raise ArgumentError.new("A shard key cannot be nil") if key.nil?
        key
      end
    end

    # Spreads keys evenly: a 64-bit FNV-1a hash of the key's text, mixed (SplitMix64's finalizer), modulo the number of
    # shards. The text of `7` and `7_i64` is the same, so a key reads and writes one shard whatever integer type carries
    # it, and the result is the same in every process and release (`Object#hash` is seeded per process, so it is not
    # used). Adding a shard moves most keys: this strategy suits a fixed shard count.
    #
    # ```
    # CQL::Sharding::Hash.new(%i[s0 s1 s2]).shard_for(1) # => :s2
    # ```
    class Hash < Strategy
      getter shards : Array(Symbol)

      def initialize(shards : Array(Symbol))
        raise ArgumentError.new("A hash strategy needs at least one shard") if shards.empty?
        raise ArgumentError.new("A hash strategy lists a shard twice: #{shards.join(", ")}") if shards.uniq.size != shards.size
        @shards = shards.dup
      end

      # *key* is an integer or a string: other values (a float, a time) have no text that is the same in every
      # process, so they raise `ArgumentError`; use a `Lookup` for them.
      def shard_for(key : DB::Any) : Symbol
        case value = key!(key)
        when Int, String then @shards[Hash.digest(value.to_s) % @shards.size]
        else                  raise ArgumentError.new("A hash strategy takes integer or string keys, got #{value.class}")
        end
      end

      # The 64-bit digest of *text* that picks the shard. Changing it moves every key: it is fixed.
      def self.digest(text : String) : UInt64
        hash = 0xcbf29ce484222325_u64
        text.each_byte { |byte| hash = (hash ^ byte) &* 0x100000001b3_u64 }
        hash = (hash ^ (hash >> 30)) &* 0xbf58476d1ce4e5b9_u64
        hash = (hash ^ (hash >> 27)) &* 0x94d049bb133111eb_u64
        hash ^ (hash >> 31)
      end
    end

    # Ranges of integer keys, each held by one shard: keys outside every range raise `ArgumentError`. A range of keys
    # (`BETWEEN`) reads only the shards whose ranges meet it.
    #
    # ```
    # CQL::Sharding::Range.new({(0_i64...1000_i64) => :old, (1000_i64..) => :new})
    # ```
    class Range < Strategy
      getter shards : Array(Symbol)
      # Each range as its first and last key (both included) and its shard.
      @ranges : Array({Int64, Int64, Symbol})

      # *ranges* maps ranges of `Int` (begin or end left open: `(1000..)`) to shards.
      def initialize(ranges : ::Hash(R, Symbol)) forall R
        raise ArgumentError.new("A range strategy needs at least one range") if ranges.empty?
        @ranges = ranges.map do |range, shard|
          first = range.begin.try(&.to_i64) || Int64::MIN
          last = range.end.try { |value| range.exclusive? ? value.to_i64 - 1 : value.to_i64 } || Int64::MAX
          raise ArgumentError.new("The range #{range} holds no key") if first > last
          {first, last, shard}
        end.as(Array({Int64, Int64, Symbol}))
        @ranges.sort_by(&.[0]).each_cons_pair do |left, right|
          raise ArgumentError.new("The ranges for :#{left[2]} and :#{right[2]} overlap at #{right[0]}") if right[0] <= left[1]
        end
        @shards = ranges.values.uniq!
      end

      def shard_for(key : DB::Any) : Symbol
        value = integer(key!(key))
        @ranges.each { |first, last, shard| return shard if first <= value <= last }
        raise ArgumentError.new("No shard range holds the key #{value}")
      end

      def shards_between(low : DB::Any, high : DB::Any) : Array(Symbol)?
        from, to = integer(key!(low)), integer(key!(high))
        @ranges.select { |first, last, _| first <= to && from <= last }.map(&.[2]).uniq!
      end

      private def integer(key : DB::Any) : Int64
        case key
        when Int then key.to_i64
        else          raise ArgumentError.new("A range strategy takes integer keys, got #{key.class}")
        end
      end
    end

    # A shard chosen by a block, for keys that live in a directory (a table of tenants, a configuration file). The
    # block must return one of *shards* for every key.
    #
    # ```
    # CQL::Sharding::Lookup.new(%i[eu us]) { |key| key.to_s.starts_with?("eu-") ? :eu : :us }
    # ```
    class Lookup < Strategy
      getter shards : Array(Symbol)

      def initialize(shards : Array(Symbol), &@lookup : DB::Any -> Symbol)
        raise ArgumentError.new("A lookup strategy needs at least one shard") if shards.empty?
        @shards = shards.dup
      end

      def shard_for(key : DB::Any) : Symbol
        shard = @lookup.call(key!(key))
        return shard if @shards.includes?(shard)
        raise ArgumentError.new("The lookup gave :#{shard} for #{key.inspect}, not one of its shards: #{@shards.join(", ")}")
      end
    end
  end
end
