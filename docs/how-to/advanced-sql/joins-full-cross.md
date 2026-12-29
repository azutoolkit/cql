---
description: "Add FULL JOIN and CROSS JOIN clauses to a CQL::Query (AppDB.query) with full and cross; on a QueryBuilder, reach them through with_query."
---

# Use FULL and CROSS Joins

## Keep Unmatched Rows from Both Sides

`full(table) { |j| ... }` matches on the condition the block returns; `j` reaches every table in the query. MySQL has no `FULL JOIN`, so emulate it there:

{% tabs %}
{% tab title="PostgreSQL, CockroachDB, SQLite" %}
```crystal
AppDB.query.from(:customers)
  .full(:orders) { |j| j.orders.customer_id.eq(j.customers.id) }
  .select(customers: [:name], orders: [:total]) # select after the join, once orders is known
  .all(as: {String?, Float64?})
# SELECT customers.name, orders.total FROM customers FULL JOIN orders ON orders.customer_id = customers.id
# => [{"Ada", 120.0}, {"Ada", 30.0}, {"Grace", 20.0}, {"Linus", nil}, {nil, 9.0}]
```

A customer without orders (`Linus`) and an order without a customer (`9.0`) both appear, with `nil` for the missing side. SQLite added `FULL JOIN` and `RIGHT JOIN` in 3.39; CQL renders them without a version check.
{% endtab %}

{% tab title="MySQL" %}
Generating a `FULL JOIN` raises `CQL::DialectError` ("MySQL does not support FULL JOIN"). Combine a `left` and a `right` join with `union`, which also removes duplicate rows:

```crystal
left_rows = AppDB.query.from(:customers)
  .left(:orders) { |j| j.orders.customer_id.eq(j.customers.id) }
  .select(customers: [:name], orders: [:total])
right_rows = AppDB.query.from(:customers)
  .right(:orders) { |j| j.orders.customer_id.eq(j.customers.id) }
  .select(customers: [:name], orders: [:total])

left_rows.union(right_rows).all(as: {String?, Float64?}) # the same five rows, in any order
# SELECT customers.name, orders.total FROM customers LEFT JOIN orders ON ...
# UNION SELECT customers.name, orders.total FROM customers RIGHT JOIN orders ON ...
```
{% endtab %}
{% endtabs %}

## Pair Every Row with Every Row

`cross(table)` takes no block and renders no `ON`:

```crystal
AppDB.query.from(:customers)
  .cross(:sizes)
  .select(customers: [:name], sizes: [:label])
  .all(as: {String, String}) # 3 customers x 2 sizes => 6 rows
# SELECT customers.name, sizes.label FROM customers CROSS JOIN sizes
```

## Use the Other Join Types

```crystal
AppDB.query.from(:customers).join(:orders) { |j| j.orders.customer_id.eq(j.customers.id) }  # INNER JOIN orders ON ...
AppDB.query.from(:customers).left(:orders) { |j| j.orders.customer_id.eq(j.customers.id) }  # LEFT JOIN orders ON ...
AppDB.query.from(:customers).right(:orders) { |j| j.orders.customer_id.eq(j.customers.id) } # RIGHT JOIN orders ON ...

# Without a block, ON comes from a foreign key the schema declares on orders:
#   foreign_key :customer_id, references: :customers
AppDB.query.from(:customers).left(:orders).select(customers: [:name], orders: [:id])
# SELECT customers.name, orders.id FROM customers LEFT JOIN orders ON orders.customer_id = customers.id
AppDB.query.from(:orders).join(:customers) # the same key from the other side: ... INNER JOIN customers ON orders.customer_id = customers.id
AppDB.query.from(customers: :c).right(orders: :o) # aliases: ... FROM customers AS c RIGHT JOIN orders AS o ON o.customer_id = c.id
# No such foreign key: ArgumentError "Could not find a foreign key relationship between ..."
```

On models, join declared associations with `User.joins(:posts)` and `left_joins`; see [Write Typed Queries](../querying/typed-where-dsl.md).

## See Also

- [Build Complex Queries](../querying/complex-queries.md)
- [Combine Queries with Set Operations](set-operations.md)
- [Write Typed Queries](../querying/typed-where-dsl.md)
- [Use CTEs and Recursive CTEs](ctes.md)
