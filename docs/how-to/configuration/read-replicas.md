---
description: "Send reads to a replica and writes to the primary with CQL::RoutedSource, CQL.connected_to and write prevention."
---

# Use a Read Replica

## Give the schema a primary and a replica

```crystal
require "cql"
require "pg"

APP_SOURCE = CQL::RoutedSource.new(
  writing: CQL::DatabaseSource.new(DB.open(ENV["DATABASE_URL"])),
  reading: CQL::DatabaseSource.new(DB.open(ENV["REPLICA_URL"])))

AppDB = CQL::Schema.define(:app, ENV["DATABASE_URL"], CQL::Adapter::Postgres, source: APP_SOURCE) do
  table :users do
    primary :id, Int64
    text :name
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AppDB, table: :users

  property name : String = ""

  def initialize(@name : String = "")
  end
end
```

Every statement runs on the writing role until you say otherwise. Each role keeps its own pool; the sources must
speak the same adapter. A role can be any symbol: pass a `Hash(Symbol, CQL::ConnectionSource)` and `writing_role:` /
`reading_role:` to `CQL::RoutedSource.new` for more than two.

## Read from the replica for a block

```crystal
count = CQL.connected_to(role: :reading) { User.count }

CQL.connected_to(role: :reading) do
  User.where(name: "Ada").all  # replica
  User.create!(name: "Grace")  # raises CQL::ReadOnlyError: the INSERT is not sent
end

CQL.connected_to(role: :reading, prevent_writes: false) do
  User.create!(name: "Grace")  # sent to the replica's source: only for a writable second database
end

CQL.connected_to?(:reading) # => false outside the block
CQL.current_role            # => nil
```

The block applies to the running fiber only; a fiber spawned inside it starts on the writing role. Nested blocks:
the innermost decides, so `connected_to(role: :writing)` inside a reading block writes to the primary. On a schema
without roles, `connected_to` changes no connection: only its write prevention applies.

{% hint style="info" %}
A transaction opened in a block keeps the role it started on until it ends, so all its statements use one
connection. `Model.on(binding)` and `Schema#bind` are not routed: a binding always wins.
{% endhint %}

## Refuse writes without switching databases

```crystal
CQL.while_preventing_writes do
  User.all                      # runs
  User.create!(name: "Ada")     # raises CQL::ReadOnlyError
  CQL.while_preventing_writes(false) { User.create!(name: "Ada") } # runs
end
```

This works on every schema, also one without roles. A write is an INSERT, UPDATE, DELETE or DDL statement, and a
locking read (`FOR UPDATE`, `FOR SHARE`, `LOCK IN SHARE MODE`). Only the refused statement is held back: a model's
`save!` has already sent its `BEGIN` and its callbacks' reads. `CQL.preventing_writes?` says whether the running fiber
refuses writes.

{% hint style="info" %}
Raw SQL is classified by its first word: `schema.exec("SET ...")`, `PRAGMA` or `VACUUM` count as writes, and a
`SELECT` that writes (`SELECT nextval(...)`, `SELECT pg_advisory_lock(...)`) counts as a read. Run those inside
`CQL.connected_to(role: :writing)`.
{% endhint %}

## Switch automatically

```crystal
AUTOMATIC_SOURCE = CQL::RoutedSource.new(
  writing: CQL::DatabaseSource.new(DB.open(ENV["DATABASE_URL"])),
  reading: CQL::DatabaseSource.new(DB.open(ENV["REPLICA_URL"])),
  automatic: true,
  sticky_for: 2.seconds)
```

With `automatic: true` a read outside any `connected_to` block goes to the reading role, a write to the writing
role, and a locking read (`FOR UPDATE`) to the writing role. After a write, the same fiber reads from the primary
for `sticky_for`, counted from the end of the transaction the write ran in, so it sees its own write while the
replica catches up. `sticky_for: 0.seconds` turns that off. Automatic switching is off by default.

Stickiness belongs to the fiber, and an HTTP server runs each request in its own fiber: a request that reads what an
earlier request wrote must say so.

```crystal
CQL.connected_to(role: :writing) { User.find_by(name: "Grace") }
```

{% hint style="warning" %}
CQL does not measure replica lag. If replication can fall more than `sticky_for` behind, read what you just
wrote inside `CQL.connected_to(role: :writing)`.
{% endhint %}

## See which role answered

```crystal
CQL::Telemetry.subscribe("roles") do |event|
  Log.info { "#{event.database} #{event.role || "-"} #{event.operation}" }
end
```

`event.role` is the role that ran the statement (nil on a schema without roles) and `event.database` the
schema's name. `APP_SOURCE.pool_stats(:reading)` gives one role's pool.

## See Also

- [Set Up Connection Pooling](connection-pooling.md)
- [Bind Models to a Database or Transaction](explicit-binding.md)
- [Telemetry](../observability/telemetry.md)
- [Error codes](../../reference/error-codes.md)
