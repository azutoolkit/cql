---
description: "Spread a table's rows over several databases with CQL::ShardedSource, shard_by and CQL.connected_to(shard:)."
---

# Shard Tables Across Databases

## Give the schema one source per shard

```crystal
require "cql"
require "pg"

TENANTS = CQL::Sharding::Hash.new(%i[s0 s1])

APP_SHARDS = CQL::ShardedSource.new({
  :s0 => CQL::DatabaseSource.new(DB.open(ENV["SHARD0_URL"])).as(CQL::ConnectionSource),
  :s1 => CQL::DatabaseSource.new(DB.open(ENV["SHARD1_URL"])).as(CQL::ConnectionSource),
}, default: :s0)

AppDB = CQL::Schema.define(:app, ENV["SHARD0_URL"], CQL::Adapter::Postgres, source: APP_SHARDS) do
  table :users do
    primary :id, Int64
    text :name
  end

  table :posts do
    primary :id, Int64
    bigint :user_id
    text :title
    shard_by :user_id, TENANTS
  end
end
```

Every shard holds the same tables. `posts` is sharded by `user_id`: each post lives on the shard `TENANTS` picks for its
user. `users` is not sharded, so its statements run on the fiber's shard, or on `default:`. Without a default, a
statement that names no shard raises `CQL::ShardNotSelectedError`.

## Let the key pick the shard

```crystal
AppDB.insert.into(:posts).values(user_id: 7, title: "Hello").commit # the shard of user 7
AppDB.query.from(:posts).where(user_id: 7).select(:title).all(String) # read from the same shard
AppDB.update.table(:posts).set(title: "Hi").where(user_id: 7).commit
AppDB.delete.from(:posts).where(user_id: 7).commit
```

CQL reads the key from the WHERE (`=`, `IN`, `AND`, `OR`, and `BETWEEN` with a range strategy) or from the inserted
rows, also inside sub-queries, CTEs, derived tables and unions. A join of tables sharded by the same key runs where
either key points. An `INSERT ... SELECT` into a sharded table runs only inside `connected_to(shard:)`, and its rows go to that shard whatever key they carry. SQL text is not parsed: `AppDB.exec`, `where("...")` and a model's cached `find` use the fiber's
shard (a cached `find` on a sharded table raises without one). An unsharded table, such as `users` here, is read from
the fiber's shard or the default.

## Shard a model

```crystal
class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AppDB, table: :posts
  shard_by :user_id

  property user_id : Int64 = 0
  property title : String = ""
end

post = Post.create!(user_id: 7_i64, title: "Hello") # the shard of user 7
post = Post.where(user_id: 7).first!                # routed by the key
post.title = "Hi"
post.save                                           # UPDATE on that shard
post.reload!
post.delete!
CQL.connected_to(shard: post.record_shard) { Post.find!(post.id!) } # by id alone
```

`shard_by` on the model names the table's shard key (the strategy stays on the table). Each record keeps the key it
was read or inserted with, and its save, update, reload and delete run on that shard. A save after the key changed
raises `ArgumentError`. `Post.find(id)` and associations read by a foreign key carry no shard key: run them inside
`connected_to(shard: record.record_shard)`, as every other write of a record (`touch`, `update_columns`,
`increment!`, soft delete, `lock!`, bulk inserts). Without a shard they raise instead of guessing one.

Validations and `before_*` callbacks run before the record's shard is chosen, so scope a `uniqueness:` rule by the key
(`uniqueness: {scope: :user_id}`). Callbacks inside the write and the delete run on the record's shard: a statement
there for another tenant raises `CQL::CrossShardError`.

## Choose a shard for a block

```crystal
CQL.connected_to(shard: :s1) do
  AppDB.query.from(:posts).select(:title).all(String) # every post on s1
  AppDB.query.from(:users).count.get(Int64)           # users on s1
end
CQL.connected_to(shard: :s1, role: :reading) { AppDB.query.from(:users).count.get(Int64) }
CQL.current_shard # => nil outside the block
```

A shard's source can be a `CQL::RoutedSource`, so each shard keeps its own primary and replicas.

## Open a transaction on a shard

```crystal
CQL.connected_to(shard: :s1) do
  AppDB.transaction do
    AppDB.insert.into(:posts).values(user_id: 8, title: "One").commit
    AppDB.update.table(:posts).set(title: "Two").where(user_id: 8).commit
  end
end
```

A transaction picks its shard when it begins, before its first statement: open it inside `connected_to(shard:)`
(or rely on `default:`). A statement for another shard inside it raises `CQL::CrossShardError`.

## Migrate every shard

```crystal
migrator = AppDB.migrator
migrator.up                                     # each shard in turn, each with its own ledger and lock
migrator.status.select(&.pending?).map(&.shard) # the shards that are behind
CQL.connected_to(shard: :s2) { migrator.up }    # one shard
```

Every shard holds every table, so a migrator applies each migration to each shard, in shard order. When one shard
fails, `CQL::ShardMigrationError` names it (its `cause` is the error): the shards before it keep what they applied,
and the next `up` continues where each shard stands. `pending?`, `check_pending!`, `Migrator.ready?` and the
`migrate`, `pending` and `status` tasks look at every shard.

The rest works on one database: `applied_migrations`, `last`, the schema file (`bootstrap_schema`,
`update_schema_file`, `verify_schema_consistency`) and the `create`, `drop`, `setup`, `reset`, `seed` and
`structure:*` tasks use the fiber's shard or the default, and raise `CQL::ShardNotSelectedError` without one. Run
them inside `connected_to(shard:)` for each shard.

## Pick a strategy

```crystal
CQL::Sharding::Hash.new(%i[s0 s1 s2])                                   # even spread, fixed shard count
CQL::Sharding::Range.new({(0_i64...1_000_i64) => :old, (1_000_i64..) => :new}) # integer key ranges
CQL::Sharding::Lookup.new(%i[eu us]) { |key| key.to_s.starts_with?("eu-") ? :eu : :us }
```

`Hash` hashes the key's text, so `7` and `7_i64` land on the same shard in every process. Adding a shard to a
`Hash` moves most keys.

{% hint style="warning" %}
CQL refuses what would span shards, before anything is sent:

- `CQL::ShardKeyMissingError`: a statement on a sharded table with no key, or keys on several shards, outside `connected_to(shard:)`.
- `CQL::CrossShardError`: keys for two shards in one statement, a key that contradicts `connected_to(shard:)`, rows for two shards in one insert, or a statement for another shard inside a transaction.
- `ArgumentError`: an UPDATE that sets the shard key, or a model save after its key changed (rows are not moved between shards).
{% endhint %}

## See Also

- [Use a Read Replica](read-replicas.md)
- [Error Codes](../../reference/error-codes.md)
- [Run Queries in Parallel](../querying/async-queries.md)
