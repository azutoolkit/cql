---
description: "Run independent queries at once with load_async, the *_async calculations, CQL.async and CQL.parallel."
---

# Run Queries in Parallel

## Start a query, wait for it later

```crystal
require "cql"
require "sqlite3"

AppDB = CQL::Schema.define(:app, "sqlite3://./app.db", CQL::Adapter::SQLite) do
  table :users do
    primary :id, Int64
    text :name
    integer :age
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  db_context schema: AppDB, table: :users

  property name : String = ""
  property age : Int32 = 0

  def initialize(@name : String = "", @age : Int32 = 0)
  end
end

total = User.count_async                       # CQL::Promise
names = User.order_by(name: :asc).pluck_async { name } # starts at once too
adults = User.where { age >= 18 }.load_async   # the relation, reading in the background

puts total.await        # waits, or raises what the query raised
puts names.await.size
adults.each { |user| puts user.name } # the first read waits for the records
```

Each `*_async` call starts its query on a new fiber with a connection of its own and returns at once. The forms
are `load_async`, `count_async`, `sum_async`, `minimum_async`, `maximum_async`, `average_async`, `pluck_async`
(columns and `as:`, or a block), `ids_async` and `exists_async`, on a relation, on the model class and on
`Model.on(binding)`. The aggregates read the plain forms' types; for a decimal column use
`CQL.async { Post.sum(:price, as: BigDecimal) }`.

A relation's query runs inline, on the caller's fiber, when the fiber has a transaction open on its schema
(another connection would not see the uncommitted rows) or the relation is bound to one connection or transaction
(`Model.on(conn)`: two fibers cannot share it). A failed `load_async` raises at every read of the relation, and a
strict-loading violation raises at the `load_async` call.

## Wait for several at once

```crystal
users, total = CQL.parallel(User.order_by(name: :asc).limit(20), User.count_async)
```

`CQL.parallel` starts every item before waiting for any: a relation is loaded and comes back as its records, a
promise is awaited. The values keep their types and order.

## Run any block on another fiber

```crystal
report = CQL.async { User.where { age >= 65 }.count + User.where { age < 18 }.count }

begin
  puts report.await(2.seconds)
rescue CQL::PromiseTimeout
  puts "still counting" # the block keeps running; a later await returns its value
end
```

`await` raises the block's exception on every call. A promise nobody awaits still runs, and its error is lost.

{% hint style="info" %}
The fiber carries the caller's `CQL.connected_to` role, `CQL.while_preventing_writes`,
`CQL::Telemetry.with_context` and, on a read replica with automatic switching, the read-your-writes window after
a write. It does not carry the request query cache. `CQL.async` knows neither your transaction nor your binding:
read those from the relation methods, not from a block.
{% endhint %}

{% hint style="warning" %}
Each running query holds a pool connection, so `checkout_timeout` and the pool size bound how many run at once. An
in-memory SQLite database is private to one connection: async queries need a file or a server.
{% endhint %}

## See Also

- [Set Up Connection Pooling](../configuration/connection-pooling.md)
- [Use a Read Replica](../configuration/read-replicas.md)
- [Find Records](find-records.md)
- [Error codes](../../reference/error-codes.md)
