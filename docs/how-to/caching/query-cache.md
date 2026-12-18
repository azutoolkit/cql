---
description: "Cache expensive results and rendered fragments in a memory or Redis store, and drop them by key or by tag."
---

# Enable Query Caching

| Piece | Class | Use it for |
| :--- | :--- | :--- |
| Value cache | `CQL::Cache::Cache`, `GlobalCache` | Results under keys you choose, with a TTL |
| Stores | `MemoryCache`, `RedisCache` | Where values live, chosen with `CacheStoreConfig` |
| Fragment cache | `FragmentCache` | Strings and query results, grouped by tags |
| Request tracking | `RequestQueryCache` | Duplicate statements in one request: [Use Per-Request Caching](per-request.md) |

## Cache a Result

CQL caches nothing on its own: wrap the call whose result you want to keep.

<!-- docs-check: setup
require "cql"
require "sqlite3"

AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    text :name
  end
  table :posts do
    primary :id, Int64, auto_increment: true
    text :title
    boolean :published, default: false
    timestamps
  end
end

class Post
  property title : String
  property published : Bool = false
  property created_at : Time?
  property updated_at : Time?

  def initialize(@title : String, @published : Bool = false)
  end
end

sql = "SELECT name FROM users WHERE id = ?"
params = [1_i64] of DB::Any

def render_sidebar(user_id) : String
  ""
end

def render_nav : String
  ""
end
-->

```crystal
titles = CQL::Cache::Cache.with_cache("homepage_titles", 1.minute) do
  Post.where(published: true).all.map(&.title)  # runs only on a miss; the value is stored as JSON
end
# miss: the block's value, Array(String); hit: the stored JSON parsed into a JSON::Any

# Keyed by a name and a Hash: "homepage:<md5 of the params>"; same return types as with_cache
CQL::Cache::Cache.cache("homepage", {"page" => 1}, 1.minute) { Post.limit(10).all.map(&.title) }

# Typed on hits too, through T.from_json
titles = CQL::Cache::GlobalCache.cache("homepage_titles:typed", 1.minute) do
  Post.where(published: true).all.map(&.title)
end

key = CQL::Cache::Cache.generate_cache_key(sql, params)  # "cql:<md5 of sql and params>"; a third argument replaces "cql"
CQL::Cache::Cache.with_cache(key, 5.minutes) { AppDB.query.from(:users).select(:name).all(as: String) }
CQL::Cache::Cache.set("ids", [1, 2] of DB::Any, 1.minute)  # as JSON: a Time reads back as a String, Bytes raise ArgumentError
CQL::Cache::Cache.get(key)      # => ["Ada"] as Array(DB::Any)?, for a cached JSON array
CQL::Cache::Cache.cached?(key)  # => true

CQL::Cache::Cache.enabled = false  # with_cache runs the block, get returns nil, cached? false
```

`with_cache` without a TTL uses `Cache.default_ttl` (1 hour). `GlobalCache` ignores `Cache.enabled` and is not counted in `Cache.stats`.

## Choose a Store

{% tabs %}
{% tab title="Memory" %}
```crystal
CQL::Cache::Cache.configure(
  CQL::Cache::CacheStoreConfig.new(type: CQL::Cache::CacheStoreType::Memory, memory_max_size: 1000)
)

store = CQL::Cache::Cache.cache_store         # a MemoryCache unless configured: per process, unbounded
store.as(CQL::Cache::MemoryCache).cleanup_expired  # expired entries are otherwise dropped when read
```

A full `MemoryCache` evicts its least recently used entry.
{% endtab %}

{% tab title="Redis" %}
```crystal
CQL::Cache::Cache.configure(
  CQL::Cache::CacheStoreConfig.new(type: CQL::Cache::CacheStoreType::Redis, redis_url: ENV["REDIS_URL"])
)

CQL::Cache::Cache.cache_store.class  # => CQL::Cache::RedisCache, shared by every process
```

Every Redis option and the environment variables are in [Configure Redis Cache](redis.md).
{% endtab %}
{% endtabs %}

Then set the TTL, or read the whole setup from the environment:

```crystal
CQL::Cache::Cache.default_ttl = 5.minutes
CQL::Cache::Cache.configure_from_env  # CQL_CACHE_* variables, see Configure Redis Cache

CQL.configure do |c|
  c.cache.on = true        # default: on when CRYSTAL_ENV is development or unset, off otherwise
  c.cache.ttl = 5.minutes  # with c.cache.on, CQL.build_schema copies it to Cache.default_ttl
end
```

## Invalidate by Key

```crystal
CQL::Cache::Cache.cache_store.delete("homepage_titles")  # one key
CQL::Cache::Cache.clear                                  # every entry in the store

class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AppDB, table: :posts
  # ...
  after_save :expire_cache     # runs on save and save!; create! and update! skip callbacks
  after_destroy :expire_cache  # runs on delete!

  private def expire_cache
    CQL::Cache::Cache.cache_store.delete("homepage_titles")
    true
  end
end
```

## Key by What the Rows Are

A relation's `cache_key_with_version` changes when its records do, so a key built from it needs no invalidation
code. `cache_key` names the query (`app_db/posts/query-<md5 of its SQL and parameters>`; a lock, comments and hints
leave it unchanged), and `cache_version` is the number of records and their latest `updated_at`, read in one query:

```crystal
recent = Post.where(published: true).order_by(id: :desc).limit(20)
recent.cache_key_with_version # => "app_db/posts/query-1b2c...-20-20261215101500123000" (20 records, latest updated_at)

# A hit returns the stored JSON as JSON::Any (see Cache a Result)
CQL::Cache::Cache.with_cache(recent.cache_key_with_version) { recent.map(&.title) }
```

`cache_version` counts the model's records: a join counts each once and a select list is ignored (a window ordered
by a select alias fails). It only sees changes that move `updated_at`: an `update_all` or raw `UPDATE` that leaves
it alone is missed, and so is a delete followed by an insert with an older `updated_at`. The timestamp has the
column's precision (milliseconds on SQLite, whole seconds on a MySQL `DATETIME` without fractional digits), so two
edits within one tick look the same. A table without `updated_at` is versioned by its count alone. A grouped
relation, and a DISTINCT one with `limit` or `offset`, raise `ArgumentError`. The key names the schema, not the
database URL: two databases behind one schema name share keys.

## Fragment Cache and Tag Invalidation

```crystal
store = CQL::Cache::MemoryCache.new(max_size: 1000)
fragments = CQL::Cache::FragmentCache.new(store, CQL::Cache::TimestampInvalidation.new(1.hour))

params = {"user_id" => 7_i64} of String => DB::Any
html = fragments.cache_fragment("sidebar", params: params, tags: ["posts", "user:7"], ttl: 10.minutes) do
  render_sidebar(7)  # returns a String; runs only on a miss
end
# key: "cql:fragment:sidebar:<md5 of the sorted params>"; the default TTL is 1 hour

fragments.get_fragment("sidebar", params)      # => String?
fragments.fragment_cached?("sidebar", params)  # => true
fragments.delete_fragment("sidebar", params)   # => true
fragments.cache_with_key("nav", ["posts"]) { render_nav }

rows = fragments.cache_query("SELECT title FROM posts WHERE published = ?", [true] of DB::Any,
  cache_tags: ["posts"], ttl: 5.minutes) do
  AppDB.query.from(:posts).select(:title).where(published: true).all(as: String).map { |t| {"title" => t} }
end
# miss: the block's value; hit: Array(Hash(String, DB::Any)) parsed from the stored JSON

fragments.invalidate_tags(["posts"])  # => 2, every entry tagged "posts", whichever call stored it

CQL::Cache::CacheKeyBuilder.new("myapp").add_component("posts").add_param("page", 2).build
# => "myapp:posts:<md5 of the parameters>"
```

Tags work with both stores; replacing an entry removes it from its tags in both stores; deleting or evicting a `MemoryCache` entry does too. Keys hash each parameter with its type, so `[1, 2]` and `["1,2"]` never share an entry.

`FragmentCache` stores each value with its strategy's metadata and asks the strategy on every read: an entry the strategy calls stale is deleted and read as a miss, whatever TTL it has left. So a `TimestampInvalidation.new(10.minutes)` caps every entry at 10 minutes, and `VersionInvalidation#increment_version(key)` drops the entry stored under that key, in the process that called it: versions are kept in memory, not in the store.

## Use an Invalidation Strategy

```crystal
versions = CQL::Cache::VersionInvalidation.new
versions.increment_version("posts")                       # => 1
versions.should_invalidate?("posts", {"version" => "0"})  # => true: behind the current version
versions.reset_version("posts")

stale = CQL::Cache::TimestampInvalidation.new(1.hour)     # default max age 1 hour
stale.should_invalidate?("k", stale.generate_metadata("k"))  # => false while younger than 1 hour

# Drop entries only once a transaction commits
deferred = CQL::Cache::TransactionAwareInvalidation.new(CQL::Cache::TimestampInvalidation.new)
deferred.around(store) do  # invalidates when the block returns, forgets the marks when it raises
  AppDB.transaction do
    Post.create!(title: "New", published: true)
    deferred.mark_for_invalidation("homepage_titles")  # or an Array of keys
    deferred.mark_tags_for_invalidation(["posts"])
  end
end
```

Marks belong to the fiber that made them, so concurrent requests do not flush or clear each other's; marks made in a fiber you `spawn` inside the block are that fiber's, not the block's. A block left with `break` or `return` drops its marks, and nested `around` calls on one fiber share theirs. `around` is what ties them to a transaction: CQL does not run them on commit by itself. Without it, call `execute_pending_invalidations(store)` after the commit and `clear_pending_invalidations` after a rollback. A rollback that raises nothing (`tx.rollback` inside the block) still returns normally, so mark after the writes you keep.

`CQL.fragment_cache` builds a `FragmentCache` from `CQL.config.cache`, with the strategy `c.cache.invalidation` names (`"timestamp"`, `"version"` or `"transaction_aware"`).

## Read Cache Statistics

```crystal
stats = CQL::Cache::Cache.stats  # CacheStats for with_cache, Cache.cache and get
stats.hits                       # => 1
stats.misses                     # => 1
stats.hit_rate                   # => 50.0 (percent; also miss_rate)
stats.average_execution_time     # seconds per request spent in blocks (also average_cache_time, uptime)
CQL::Cache::Cache.reset_stats

CQL::Cache::Cache.statistics["cache_store_type"]  # "memory" or "redis", merged with the store's stats
CQL::Cache::Cache.cache_store.stats               # the store's own: hits, misses, hit_rate_percent, sets, deletes, evictions
fragments.stats                                   # the store's, plus fragment_cache_enabled and invalidation_strategy
puts CQL::Cache::Cache.performance_summary
```

When the block runs every time, check `Cache.enabled?` and that the key holds no timestamps or object ids. When `invalidate_tags` returns 0, the entries were stored without tags or have expired.

## See Also

- [Configure Redis Cache](redis.md)
- [Use Per-Request Caching](per-request.md)
- [Optimize Queries](../performance/optimize-queries.md)
- [Avoid N+1 Queries](../performance/n-plus-one.md)
