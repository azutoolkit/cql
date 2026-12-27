---
description: "Combine conditions, subqueries, aggregates, grouping, joins and raw SQL in one query."
---

# Build Complex Queries

## Chain Conditions

<!-- docs-check: setup
require "cql/decimal"

class User
  property role : String = "member"
end

class Post
  property published : Bool = false
  property views_count : Int64 = 0
  property status : String = "draft"
  property year : Int32 = 2026
  property category_id : Int64?
end

class Product
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :products
  property category : String
  property price : BigDecimal

  def initialize(@category : String, @price : BigDecimal)
  end
end
-->

```crystal
Post.where(published: true)
  .where { views_count > 100 }
  .order_by(created_at: :desc)
  .limit(10)
  .all
# ... WHERE (posts.published = ?) AND (posts.views_count > ?) ORDER BY posts.created_at DESC LIMIT ?

User.where { (active == true) & ((role == "admin") | (role == "moderator")) }.all
# ... WHERE (users.active = ?) AND ((users.role = ?) OR (users.role = ?))
```

## Filter by a Subquery

```crystal
# ✅ One statement: pass a CQL::Query to in through the model's table_column
published_authors = AppDB.query.from(:posts).select(:user_id).where(published: true)
User.where { User.table_column(:id).in(published_authors) }.all
# ... WHERE users.id IN (SELECT posts.user_id FROM posts WHERE posts.published = ?)

# Two statements: collect the ids, then bind them (typed columns take an Array)
author_ids = Post.where(published: true).pluck { user_id }.compact # user_id : Int64? reads Array(Int64?)
User.where { id.in(author_ids) }.all  # ... WHERE users.id IN (?, ?, ...)
```

## Aggregate

```crystal
User.count                                  # SELECT COUNT(*) FROM users
User.where(active: true).count              # SELECT COUNT(*) FROM users WHERE users.active = ?
Post.where(published: true).sum(:views_count) # SELECT SUM(posts.views_count) FROM posts WHERE ...
User.where(active: true).avg(:age)          # SELECT AVG(users.age) ...; average is the same
Post.min(:views_count)                      # min / max read numeric columns
Post.max(:views_count)
Post.order_by(created_at: :asc).first          # the oldest row: order instead of min on a Time column
Post.calculate(:sum, :views_count)          # the aggregate by name: count, sum, average, minimum, maximum
```

## Group and Filter Groups

On a grouped model query, `grouped_count`, `grouped_sum`, `grouped_average`, `grouped_minimum` and
`grouped_maximum` return a `Hash` from each group's value to its aggregate, in the query's order. `keys:` gives the
key's type (one type, a nilable one such as `String?` when the group column holds NULL, or a `Tuple` type for
several group columns) and `as:` the value's. A group whose values are all NULL maps to `nil` for sum, average,
minimum and maximum, and to 0 for `grouped_count(:column)`. `where`, `having`, `limit` and `offset` apply as written;
the query's `select` and `distinct` are replaced, and only its order on group columns is kept:

```crystal
Post.group(:status).grouped_count(keys: String)            # => {"draft" => 2, "live" => 5}
# SELECT posts.status, COUNT(*) FROM posts GROUP BY posts.status
Post.where(published: true).group(:user_id).grouped_sum(:views_count, keys: Int64, as: Int64)
Post.group(:status, :year).grouped_count(keys: Tuple(String, Int32)) # => {{"live", 2026} => 5, ...}
Product.group(:category).grouped_average(:price, keys: String, as: BigDecimal) # with require "cql/decimal"
```

Without `keys:` the key is a `DB::Any`; without `as:` the value is `Int64 | Int32 | Float64`, which fits SQLite, and
the sums, averages and extremes of integer columns on PostgreSQL. MySQL's sums and averages, and those of a decimal
column, are decimals: read them with `as: BigDecimal`. `calculate` refuses a grouped query.

For other row shapes, group on `CQL::Query` (`AppDB.query`) and give `all` the row shape:

```crystal
rows = AppDB.query
  .from(:posts)
  .select(:category_id, count: :id)
  .group(:category_id)
  .having { count(:id) > 5 }
  .all(as: {Int64, Int64})
# SELECT posts.category_id, COUNT(posts.id) FROM posts GROUP BY posts.category_id HAVING COUNT(posts.id) > ?
rows.each { |category_id, post_count| puts "#{category_id}: #{post_count}" }

# ❌ One COUNT query per user
User.where(active: true).all.map { |user| {user, Post.where(user_id: user.id!).count} }

# ✅ One grouped query
counts = Post.where(published: true).group(:user_id).grouped_count(keys: Int64)
top_authors = counts.to_a.sort_by { |(_, posts)| -posts }.first(10)
```

## Order and Deduplicate

```crystal
Post.order_by(published: :desc, created_at: :desc).all
# ... ORDER BY posts.published DESC, posts.created_at DESC

Post.distinct_values(:category_id, as: Int64)                  # => [1, 2, 3]
Post.where(published: true).distinct_values(:category_id, as: Int64)
# SELECT DISTINCT posts.category_id FROM posts WHERE posts.published = ?
```

To read single columns or partial rows, see [Read Values Without Records](find-records.md#read-values-without-records) and [Select Columns](typed-where-dsl.md#select-columns).

Rename a column in the result with `column: :alias`, and qualify names with the table alias in a self-join:

```crystal
AppDB.query.from(:users).select(:email, name: :full_name)
# SELECT users.email, users.name AS full_name FROM users

AppDB.query.from({:users => :a}, {:users => :b}).select("a.name", "b.name").where("b.age": 30)
# SELECT a.name, b.name FROM users AS a, users AS b WHERE b.age = ?
```

`distinct_on` keeps the first row of each group, in the query's order:

```crystal
AppDB.query.from(:posts).select(:user_id, :title)
  .order(user_id: :asc, created_at: :desc)
  .distinct_on(:user_id)
```

{% tabs %}
{% tab title="PostgreSQL, CockroachDB" %}
```sql
SELECT DISTINCT ON (posts.user_id) posts.user_id, posts.title FROM posts ORDER BY posts.user_id ASC, posts.created_at DESC
```
{% endtab %}

{% tab title="SQLite, MySQL" %}
Generating the SQL raises `CQL::DialectError` ("SQLite does not support DISTINCT ON", and likewise on MySQL). Number the rows with `ROW_NUMBER()` in a CTE and keep row 1 instead, as in [Filter on a Window Result](../advanced-sql/window-functions.md#filter-on-a-window-result).
{% endtab %}
{% endtabs %}

## Query Associated Records

An association collection's `where`, `order`, `order_by`, `limit` and `offset` return the same relation as the model, scoped to the parent: `user.posts.where { published == true }.order_by(id: :desc)` (see [Read the Posts](../relationships/has-many.md#read-the-posts)). To join associations, use `User.joins(:posts)` and `left_joins` from [Join Associations](typed-where-dsl.md#join-associations).

To select by whether an associated row exists:

```crystal
User.where.missing(:posts)      # ... LEFT JOIN posts ON posts.user_id = users.id WHERE posts.user_id IS NULL
User.where.associated(:posts)   # ... INNER JOIN posts ON posts.user_id = users.id
```

`where.associated` is an inner join, so a user with three posts comes back three times; add `.distinct` to read each
once. Like `left_joins`, `where.missing` raises when the association's table is already in the query (joined before,
or the model's own table).

## Fall Back to Raw SQL

For a fragment inside a query, see [Use Raw SQL Fragments Safely](../advanced-sql/raw-fragments.md). Run a whole statement on a pooled connection and map the rows yourself:

```crystal
rows = AppDB.exec_query do |conn|
  conn.query_all(<<-SQL, as: {String, Int64})
    SELECT u.name, COUNT(p.id) AS post_count
    FROM users u
    LEFT JOIN posts p ON p.user_id = u.id AND p.published = 1 -- SQLite stores booleans as 1/0
    GROUP BY u.id
    ORDER BY post_count DESC
    LIMIT 10
    SQL
end
```

## See Also

- [Filter with Where Clauses](filter-records.md)
- [Write Typed Queries](typed-where-dsl.md)
- [Create Query Scopes](scopes.md)
- [Use CTEs and Recursive CTEs](../advanced-sql/ctes.md)
- [Use Window Functions](../advanced-sql/window-functions.md)
- [Use Raw SQL Fragments Safely](../advanced-sql/raw-fragments.md)
