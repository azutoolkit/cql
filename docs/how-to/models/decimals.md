---
description: "Declare an exact decimal column and read it as a BigDecimal in a model, with what each database keeps."
---

# Store Exact Decimals

A `Float64` cannot hold `0.1`; money and measurements need a decimal column and a `BigDecimal` property.

## Declare the Column and the Model

```crystal
require "cql"
require "cql/decimal" # after cql; needs libgmp (libgmp-dev on Debian and Ubuntu, gmp on macOS and Alpine)

Shop = CQL::Schema.define(:shop, adapter: CQL::Adapter::Postgres, uri: ENV["DATABASE_URL"]) do
  table :products do
    primary :id, Int64, auto_increment: true
    text :name
    decimal :price, precision: 10, scale: 2 # price NUMERIC(10, 2) NOT NULL
    decimal :discount, precision: 5, scale: 4, null: true
  end
end

class Product
  include CQL::ActiveRecord::Model(Int64)
  db_context Shop, :products

  property name : String
  property price : BigDecimal
  property discount : BigDecimal?

  def initialize(@name : String, @price : BigDecimal, @discount : BigDecimal? = nil)
  end
end

product = Product.new("Tea", BigDecimal.new("0.1") + BigDecimal.new("0.2"))
product.save!
Product.find!(product.id.not_nil!).price # => 0.3, exactly
```

`precision` is the number of digits kept in all, `scale` those after the point. MySQL declares `DECIMAL(10, 2)`. In a migration, add one to an existing table with `add_column :price, CQL::Decimal, precision: 10, scale: 2, null: true` ([Add Columns](../migrations/add-columns.md#add-a-decimal-column)).

`cql/decimal` is a separate file because Crystal's `big` links libgmp and nothing else in CQL does. Without it, a model with a `BigDecimal` property does not compile, and the error names the require.

## Query by a Decimal

```crystal
Product.where { price > BigDecimal.new("9.5") }.all # typed block: a BigDecimal
Product.where(price: "19.99").all                   # keyword and hash forms: decimal text
Product.order_by(price: :asc).all                           # ordered as numbers on every database
Product.sum(:price, as: BigDecimal)                 # also avg, min, max; nil over no rows
Product.update!(product.id.not_nil!, price: "24.50")
Product.create!(name: "Mug", price: "7.25")
```

A `BigDecimal` is taken by a model property and by a typed `where` block. Everywhere else a decimal value is decimal text, which the database stores and compares as a number: the keyword and hash forms of `where`, `find_by`, `create!`, `find_or_create_by`, `insert_all`, `upsert_all` and the class-level `update!` take a `String` and do not compile or raise with a `BigDecimal`.

Read an aggregate of a decimal column with `as: BigDecimal`. The plain `sum(:price)` reads an integer or a float, which is not what PostgreSQL returns for a decimal: there it raises `DB::ColumnTypeMismatchError`.

## What Each Database Keeps

| Database | Kept exactly | Otherwise |
| :--- | :--- | :--- |
| PostgreSQL, CockroachDB | every digit, on both drivers | A stored `NaN` cannot be read: it raises `CQL::Error` |
| SQLite | a whole number that fits 64 bits, and a value a 64-bit float hands back as written (15 significant digits, or a float's own shortest form): it stores a `NUMERIC` value as one or the other, and a model binds it as that number | saving the record raises `CQL::SQLiteUnsupportedFeatureError` instead of rounding, after its `before_save` callbacks ran |
| MySQL | a value a 64-bit float hands back as written: the server stores every digit, but the `mysql` shard reads a `DECIMAL` as `Float64` | saving the record raises `CQL::MySqlUnsupportedFeatureError` instead of rounding |

{% hint style="warning" %}
The refusal covers what a record writes with `save`, `save!`, `create!(record)` or `update!`. Decimal text passed to `insert_all`, `upsert_all`, the keyword forms or raw SQL is not checked, and a value another program stored with more digits is read rounded on SQLite and MySQL. On MySQL, text compared with a `DECIMAL` column is compared as a float, so `where(price: "...")` with more than 15 significant digits can match a neighbouring value.
{% endhint %}

## See Also

- [Migration DSL: Column options](../../reference/api/migration-dsl.md#column-options)
- [Database Support](../../reference/database-support.md#schema-changes)
- [Define a Model](define-model.md)
- [Track Changes and Update Only Changed Columns](dirty-tracking.md)
