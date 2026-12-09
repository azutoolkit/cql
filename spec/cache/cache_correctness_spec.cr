require "../spec_helper"
require "../../src/cache/fragment_cache"

private def fragment_cache(strategy = CQL::Cache::TimestampInvalidation.new, store = CQL::Cache::MemoryCache.new)
  CQL::Cache::FragmentCache.new(store, strategy, CQL::Cache::CacheConfig.new)
end

describe CQL::Cache::KeySignature do
  it "tells apart values that print the same" do
    signature = ->(values : Array(DB::Any)) { CQL::Cache::KeySignature.of(values) }
    signature.call(["1,2"] of DB::Any).should_not eq(signature.call([1, 2] of DB::Any))
    signature.call([1] of DB::Any).should_not eq(signature.call(["1"] of DB::Any))
    signature.call([nil] of DB::Any).should_not eq(signature.call([""] of DB::Any))
    signature.call(["a", "b"] of DB::Any).should_not eq(signature.call(["a;String#1:b"] of DB::Any))
  end

  it "keeps the SQL apart from its values" do
    CQL::Cache::KeySignature.of("SELECT 1", ["2"] of DB::Any)
      .should_not eq(CQL::Cache::KeySignature.of("SELECT 12", [] of DB::Any))
  end

  it "does not depend on the order parameters were added in" do
    one = {"a" => 1, "b" => 2} of String => DB::Any
    other = {"b" => 2, "a" => 1} of String => DB::Any
    CQL::Cache::KeySignature.of(one).should eq(CQL::Cache::KeySignature.of(other))
  end
end

describe "cache keys" do
  it "gives queries with different parameter lists different keys" do
    cache = fragment_cache
    cache.generate_query_key("SELECT ?", ["1,2"] of DB::Any).should_not eq(cache.generate_query_key("SELECT ?", [1, 2] of DB::Any))
    CQL::Cache::Cache.generate_cache_key("SELECT ?", [1] of DB::Any).should_not eq(CQL::Cache::Cache.generate_cache_key("SELECT ?", ["1"] of DB::Any))
  end

  it "gives fragments and built keys with different parameters different keys" do
    cache = fragment_cache
    cache.generate_fragment_key("sidebar", {"a" => "1&b=2"} of String => DB::Any)
      .should_not eq(cache.generate_fragment_key("sidebar", {"a" => "1", "b" => "2"} of String => DB::Any))
    CQL::Cache::CacheKeyBuilder.new.add_param("a", "1&b=2").build
      .should_not eq(CQL::Cache::CacheKeyBuilder.new.add_param("a", "1").add_param("b", "2").build)
  end

  it "does not serve one query the rows cached for another" do
    cache = fragment_cache
    first = cache.cache_query("SELECT ?", ["1,2"] of DB::Any) { [{"n" => "text"}] }
    second = cache.cache_query("SELECT ?", [1, 2] of DB::Any) { [{"n" => "numbers"}] }
    first.first["n"].should eq("text")
    second.first["n"].should eq("numbers")
  end
end

describe CQL::Cache::FragmentCache do
  it "drops a fragment its version strategy has moved past" do
    versions = CQL::Cache::VersionInvalidation.new
    cache = fragment_cache(versions)
    key = cache.generate_fragment_key("sidebar")
    calls = 0
    render = -> { cache.cache_fragment("sidebar") { (calls += 1).to_s } }

    render.call.should eq("1")
    render.call.should eq("1")
    versions.increment_version(key)
    cache.fragment_cached?("sidebar").should be_false
    render.call.should eq("2")
  end

  it "drops a fragment older than its timestamp strategy allows, whatever its TTL" do
    cache = fragment_cache(CQL::Cache::TimestampInvalidation.new(20.milliseconds))
    cache.cache_fragment("sidebar", ttl: 1.hour) { "old" }
    cache.get_fragment("sidebar").should eq("old")
    sleep 40.milliseconds
    cache.get_fragment("sidebar").should be_nil
  end

  it "reads a value written without an entry as a miss" do
    store = CQL::Cache::MemoryCache.new
    cache = fragment_cache(store: store)
    store.set(cache.generate_fragment_key("sidebar"), "plain text from an earlier version")
    cache.get_fragment("sidebar").should be_nil
  end

  it "still invalidates by tag" do
    cache = fragment_cache
    cache.cache_fragment("a", tags: ["posts"]) { "a" }
    cache.cache_fragment("b", tags: ["posts"]) { "b" }
    cache.invalidate_tags(["posts"]).should eq(2)
    cache.get_fragment("a").should be_nil
  end
end

describe CQL::Cache::MemoryCache do
  it "evicts the least recently used entry after a deleted key is set again" do
    cache = CQL::Cache::MemoryCache.new(max_size: 2)
    cache.set("a", "1")
    cache.delete("a")
    cache.set("b", "2")
    cache.set("a", "3")
    cache.set("c", "4") # full: b is the oldest

    cache.get("b").should be_nil
    cache.get("a").should eq("3")
    cache.get("c").should eq("4")
  end

  it "evicts by use, not by insertion, after tags removed entries" do
    cache = CQL::Cache::MemoryCache.new(max_size: 2)
    cache.set("a", "1")
    cache.tag_cache("a", ["t"])
    cache.invalidate_tags(["t"]).should eq(1)
    cache.set("b", "2")
    cache.set("a", "3")
    cache.get("b") # b is now the most recently used
    cache.set("c", "4")

    cache.get("a").should be_nil
    cache.get("b").should eq("2")
  end

  it "does not let the tags of a replaced value remove the new one" do
    cache = CQL::Cache::MemoryCache.new
    cache.set("a", "old")
    cache.tag_cache("a", ["t"])
    cache.set("a", "new")

    cache.invalidate_tags(["t"]).should eq(0)
    cache.get("a").should eq("new")
    cache.stats["tags_count"].should eq(0)
  end

  it "forgets the tags of entries it deletes, evicts or expires" do
    cache = CQL::Cache::MemoryCache.new(max_size: 1)
    cache.set("a", "1")
    cache.tag_cache("a", ["t", "u"])
    cache.delete("a")
    cache.stats["tags_count"].should eq(0)

    cache.set("b", "1")
    cache.tag_cache("b", ["t"])
    cache.set("c", "2") # evicts b
    cache.stats["tags_count"].should eq(0)

    cache.set("c", "3", 10.milliseconds)
    cache.tag_cache("c", ["t"])
    sleep 20.milliseconds
    cache.get("c").should be_nil
    cache.stats["tags_count"].should eq(0)
  end
end

describe CQL::Cache::TransactionAwareInvalidation do
  it "keeps what each fiber marked apart" do
    store = CQL::Cache::MemoryCache.new
    deferred = CQL::Cache::TransactionAwareInvalidation.new(CQL::Cache::TimestampInvalidation.new)
    store.set("mine", "1")
    store.set("theirs", "2")
    deferred.mark_for_invalidation("mine")

    done = Channel(Nil).new
    spawn do
      deferred.mark_for_invalidation("theirs")
      deferred.clear_pending_invalidations # their rollback
      done.send(nil)
    end
    done.receive

    deferred.execute_pending_invalidations(store)
    store.get("mine").should be_nil
    store.get("theirs").should eq("2")
  end

  it "invalidates after the block, and not when it raises" do
    store = CQL::Cache::MemoryCache.new
    deferred = CQL::Cache::TransactionAwareInvalidation.new(CQL::Cache::TimestampInvalidation.new)
    store.set("a", "1")

    expect_raises(Exception, "rolled back") do
      deferred.around(store) do
        deferred.mark_for_invalidation("a")
        raise "rolled back"
      end
    end
    store.get("a").should eq("1")

    deferred.around(store) { deferred.mark_for_invalidation("a") }
    store.get("a").should be_nil
  end

  it "drops the marks of a block left with break" do
    store = CQL::Cache::MemoryCache.new
    deferred = CQL::Cache::TransactionAwareInvalidation.new(CQL::Cache::TimestampInvalidation.new)
    store.set("a", "1")

    deferred.around(store) do
      deferred.mark_for_invalidation("a")
      break
    end
    deferred.execute_pending_invalidations(store)
    store.get("a").should eq("1")
  end
end

describe CQL::Cache::RedisCache do
  available = begin
    Redis::PooledClient.new(url: "redis://localhost:6379/15").ping == "PONG"
  rescue
    false
  end

  if available
    raw = Redis::PooledClient.new(url: "redis://localhost:6379/15")
    cache = CQL::Cache::RedisCache.new(CQL::Cache::RedisCache::Config.new(url: "redis://localhost:6379/15", key_prefix: "correctness"))

    before_each { cache.clear }
    after_each { cache.clear }

    it "clears and counts more keys than one SCAN batch holds" do
      total = CQL::Cache::RedisCache::SCAN_BATCH * 2 + 7
      total.times { |index| cache.set("key#{index}", "v") }
      cache.tag_cache("key0", ["t"])
      cache.increment_version("posts")

      cache.size.should eq(total)
      cache.clear.should be_true
      cache.size.should eq(0)
      raw.keys("correctness:*").should be_empty
    end

    it "does not let the tags of a replaced value remove the new one" do
      cache.set("a", "old")
      cache.tag_cache("a", ["t"])
      cache.set("a", "new", 1.minute)

      cache.invalidate_tags(["t"]).should eq(0)
      cache.get("a").should eq("new")
      raw.pttl("correctness:a").should be_close(60_000, 5_000)
      raw.exists("correctness:a:tags").should eq(0)
    end

    it "drops the tags of values replaced by set_multi and of a key set again after a delete" do
      cache.set_multi({"a" => "old", "b" => "old"})
      cache.tag_cache("a", ["t"])
      cache.tag_cache("b", ["t"])
      cache.set_multi({"a" => "new"})
      cache.delete("b")
      cache.set("b", "new")

      cache.invalidate_tags(["t"]).should eq(0)
      cache.get_multi(["a", "b"]).should eq({"a" => "new", "b" => "new"})
    end

    it "clears and counts only its own keys when its prefix holds glob characters" do
      starred = CQL::Cache::RedisCache.new(CQL::Cache::RedisCache::Config.new(url: "redis://localhost:6379/15", key_prefix: "correct*"))
      cache.set("kept", "v")
      starred.set("own", "v")

      starred.size.should eq(1)
      starred.clear.should be_true
      cache.get("kept").should eq("v")
      starred.get("own").should be_nil
    end

    it "lets the tag sets of expiring entries expire with them" do
      cache.set("short", "v", 30.seconds)
      cache.set("long", "v", 2.minutes)
      cache.tag_cache("short", ["t"])
      cache.tag_cache("long", ["t"])

      raw.pttl("correctness:tag:t").should be_close(120_000, 5_000)
      raw.pttl("correctness:short:tags").should be_close(30_000, 5_000)
    end

    it "keeps a tag set that holds an entry without a TTL" do
      cache.set("short", "v", 30.seconds)
      cache.set("forever", "v")
      cache.tag_cache("short", ["t"])
      cache.tag_cache("forever", ["t"])
      raw.pttl("correctness:tag:t").should eq(-1)
    end

    it "does not tag a key that does not exist, and leaves the tag set's TTL alone" do
      cache.set("short", "v", 30.seconds)
      cache.tag_cache("short", ["t"])
      cache.tag_cache("missing", ["t"]).should be_false
      raw.pttl("correctness:tag:t").should be_close(30_000, 5_000)
      raw.smembers("correctness:tag:t").should eq(["correctness:short"])
    end

    it "keeps one TTL when fibers tag entries of different lifetimes at once" do
      cache.set("long", "v", 2.minutes)
      20.times { |index| cache.set("short#{index}", "v", 5.seconds) }
      done = Channel(Nil).new
      spawn { cache.tag_cache("long", ["t"]); done.send(nil) }
      20.times { |index| spawn { cache.tag_cache("short#{index}", ["t"]); done.send(nil) } }
      21.times { done.receive }
      raw.pttl("correctness:tag:t").should be_close(120_000, 5_000)
    end

    it "raises instead of reporting version 1 when Redis cannot be reached" do
      unreachable = CQL::Cache::RedisCache.new("redis://localhost:1/0", "correctness")
      expect_raises(Exception) { unreachable.increment_version("posts") }
    end
  else
    pending "RedisCache correctness (Redis not available)"
  end
end
