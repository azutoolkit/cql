---
description: "Filter, order and join model queries with bare column names that the compiler checks."
---

# Write Typed Queries

The examples use a `User` with `name`, `email`, `role`, `status : String`, `age : Int32`, `score : Float64?` and `created_at : Time?`, which `has_one :profile` (`country : String`) and `has_many :posts`.

## Filter with Bare Column Names

<!-- docs-check: setup
require "cql"
require "sqlite3"

AppDB = CQL::Schema.define(:app_db, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :users do
    primary :id, Int64, auto_increment: true
    text :name
    text :email
    text :role
    text :status
    integer :age
    float :score, null: true
    timestamps
  end
  table :profiles do
    primary :id, Int64, auto_increment: true
    text :country
    bigint :user_id, null: true
    bigint :author_id, null: true
  end
  table :posts do
    primary :id, Int64, auto_increment: true
    text :title
    bigint :views_count, default: 0
    bigint :user_id, null: true
    bigint :author_id, null: true
  end
  table :tasks do
    primary :id, Int64, auto_increment: true
    text :status
    float :score, null: true
  end
  table :authors do
    primary :id, Int64, auto_increment: true
    text :name
  end
  table :tags do
    primary :id, Int64, auto_increment: true
    text :name
    bigint :post_id
  end
  table :comments do
    primary :id, Int64, auto_increment: true
    text :body
    bigint :post_id
  end
  table :votes do
    primary :id, Int64, auto_increment: true
    bigint :comment_id
  end
end

class User
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :users
  property name : String
  property email : String
  property role : String
  property status : String
  property age : Int32
  property score : Float64?
  property created_at : Time?
  property updated_at : Time?
  has_many :posts, Post, foreign_key: :user_id
  has_one :profile, Profile, foreign_key: :user_id

  def initialize(@name : String, @email : String, @role : String, @status : String, @age : Int32)
  end
end

class Author
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :authors
  property name : String
  has_one :profile, Profile, foreign_key: :author_id
  has_many :posts, Post, foreign_key: :author_id

  def initialize(@name : String)
  end
end

class Profile
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :profiles
  property country : String
  property user_id : Int64?
  property author_id : Int64?

  def initialize(@country : String)
  end
end

class Post
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :posts
  property title : String
  property views_count : Int64 = 0
  property user_id : Int64?
  property author_id : Int64?
  belongs_to :user, User, foreign_key: :user_id
  belongs_to :author, Author, foreign_key: :author_id
  has_many :tags, Tag, foreign_key: :post_id
  has_many :comments, Comment, foreign_key: :post_id

  def initialize(@title : String)
  end
end

class Tag
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :tags
  property name : String
  property post_id : Int64

  def initialize(@name : String, @post_id : Int64)
  end
end

class Comment
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :comments
  property body : String
  property post_id : Int64
  belongs_to :post, Post, foreign_key: :post_id
  has_many :votes, Vote, foreign_key: :comment_id

  def initialize(@body : String, @post_id : Int64)
  end
end

class Vote
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :votes
  property comment_id : Int64

  def initialize(@comment_id : Int64)
  end
end

class Task
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :tasks
  property status : String
  property score : Float64?

  def initialize(@status : String)
  end
end
-->

```crystal
User.query.where { (age >= 18) & (status == "active") }
# ... WHERE (users.age >= ?) AND (users.status = ?)   params: [18, "active"]

User.query.where { (age < 18) | (age > 65) }   # ... WHERE (users.age < ?) OR (users.age > ?)
User.query.where { (status == "banned").not }  # ... WHERE NOT (users.status = ?)
User.query.where { age > 1 }.where { status == "x" } # ... WHERE (users.age > ?) AND (users.status = ?)

User.query.where { |user| user.age < 30 }      # the block may take the columns as a parameter
User.where { age > 1 }                         # the model class has where { } too
```

Parenthesise each comparison: `&` and `|` bind tighter than `>=` and `==` in Crystal.

## Use the Operators

```crystal
# ==, !=, <, <=, >, >= and eq, neq, lt, lte, gt, gte: every column
User.query.where { age.eq(3) | age.gte(9) }
# == nil, != nil, null, not_null: every column
User.query.where { score == nil }              # ... WHERE users.score IS NULL
User.query.where { score.not_null }            # ... WHERE users.score IS NOT NULL
# in, not_in (an Array), between: every column
User.query.where { age.in([1, 2, 3]) & age.between(1, 9) }
User.query.where { id.in([] of Int64) }  # ... WHERE 1 = 0: an empty list matches no row (not_in: every row)
# like, not_like, ilike, not_ilike, eq_ignore_case, contains, starts_with, ends_with: String columns
User.query.where { name.like("A%") }           # ... WHERE users.name LIKE ?
User.query.where { name.contains("50%") }      # ... WHERE users.name LIKE ? ESCAPE '!': see Filter with Where Clauses
# json_eq, json_contains: JSON::Any columns; see Query JSON and Geospatial Columns

User.query.where { id == 7 }                   # an integer literal fits an Int64 column
User.query.where { score > 1 }                 # and a Float64 column: bound as 1.0
Post.query.where { views_count > id }          # another column of the same type: posts.views_count > posts.id
```

## Let the Compiler Catch Mistakes

None of these lines compiles; the comment quotes the compiler:

<!-- docs-check: compile-fail -->
```crystal
User.query.where { agee > 1 }                  # undefined local variable or method 'agee' for User::Columns
User.query.where { age > "old" }               # CQL: cannot compare a Int32 column with String using `>`
User.order_by(nope: :asc)                      # CQL order_by: User has no column `nope`. Columns: id, name, ...
User.where(agee: 30)                           # CQL: User has no column `agee`. Its columns: ...
User.create!(nmae: "A")                        # CQL: User has no column `nmae`. ... Declare it as a property ...
User.joins(:posts) { posts.nope == 1 }         # undefined method 'nope' for Post::Columns
User.joins(:post)                              # ... to match a member of enum User::Association. Did you mean :posts?
User.preload(:nope)                            # ... to match a member of enum User::Association. Options are: ...
User.joins(postz: :comments)                   # CQL: User has no association `postz`. Its associations: posts ...
```

These compile and raise when they run:

```crystal
# ❌ Runtime ArgumentError
User.joins("nope")                  # User has no association :nope. Associations: posts, profile
User.query.select(:name, :nope)     # User has no column :nope in table users. Columns: id, name, ...
User.query.where { age == 3_000_000_000 } # ArgumentError: 3000000000 does not fit a Int32 column (users.age)

# ❌ Runtime CQL::UnknownColumnError
User.where({:agee => 30})           # the Hash form is checked when it runs
```

Keyword keys are checked against the model's stored properties (under their `DB::Field` key), plus `id`. A column
of a joined table takes its table (`User.joins(:posts).where("posts.title": "x")`), and a qualified key is checked
when the query runs. Writes (`create!`, `update!`, `build`, `create_with`) also accept a property the database does
not store, `@[DB::Field(ignore: true)]` with a setter, such as a password confirmation. To filter on a column the
model does not map, use the Hash form.

Association names in `joins`, `left_joins`, `preload`, `where.missing` and `where.associated` are checked the same
way: each model has an `Association` enum of its associations, and a literal name (`:posts`) is taken as one of its
members. A name known only at run time is passed as a String (`joins(name.to_s)`) and checked when the call runs. In
`joins(posts: :comments)` the keys are checked when the program compiles and the names below them when it runs. On a
bound model (`User.on(tx).joins(:posts)`) the names are checked when the call runs: Crystal hands them to the bound
model's `method_missing` before it would convert them. A `many_to_many` name compiles (`preload` takes it), but
`joins` and `where.missing` raise for it when they run: join its join table by hand.

<details>

<summary>Full compiler output for the String comparison</summary>

```text
Showing last frame. Use --error-trace for full trace.

There was a problem expanding macro 'macro_140604030851904'

Code in src/active_record/dsl/column.cr:14:7

 14 | {% for name, sql in {"==" => "=", "!=" => "!=", "<" => "<", "<=" => "<=", ">" => ">", ">=" => ">=",
      ^
Called macro defined in src/active_record/dsl/column.cr:14:7

 14 | {% for name, sql in {"==" => "=", "!=" => "!=", "<" => "<", "<=" => "<=", ">" => ">", ">=" => ">=",

Which expanded to:

   147 |
   148 |         def >(other : U) : NoReturn forall U
 > 149 |           {% raise "CQL: cannot compare a #{T} column with #{U} using `>`; use a #{T} value or another #{T} column" %}
                      ^----
Error: CQL: cannot compare a Int32 column with String using `>`; use a Int32 value or another Int32 column
```

</details>

## Order with order_by

```crystal
User.order_by(created_at: :desc, name: :asc)
# ... ORDER BY users.created_at DESC, users.name ASC
```

The untyped `order(name: :asc)` works too, without the compile-time check.

Add `_nulls_first` or `_nulls_last` to place NULLs (SQLite 3.30 or later) (MySQL has no `NULLS` clause, so CQL sorts on `IS NULL` first there):

```crystal
Task.order_by(score: :desc_nulls_last)
# ... ORDER BY tasks.score DESC NULLS LAST
# MySQL: ORDER BY tasks.score IS NULL ASC, tasks.score DESC
```

`reverse_order` flips the NULLs too (`DESC NULLS LAST` becomes `ASC NULLS FIRST`).

## Order by a List of Values

`in_order_of(column, values)` sorts rows in the order of `values` and keeps only those rows; `filter: false` keeps
the others, after the listed ones. The values are bound as parameters:

```crystal
Task.in_order_of(:status, ["review", "live"])
# ... WHERE tasks.status IN (?, ?) ORDER BY CASE tasks.status WHEN ? THEN 0 WHEN ? THEN 1 ELSE 2 END ASC
Task.in_order_of(:status, ["live"], filter: false)
```

With no values it matches nothing (`filter: false`: it changes nothing). Orders are kept one per column, so a later
`order_by` on the same column replaces the `CASE`. A `nil` in the list never matches. PostgreSQL refuses it with
`distinct` unless the column is selected.

## Join Associations

`joins(:assoc)` and `left_joins(:assoc)` take a `has_one`, `has_many` or `belongs_to` association. The optional block adds typed conditions to the `ON` clause and reaches the association's columns by name:

```crystal
User.joins(:profile) { profile.country == "US" }
# INNER JOIN profiles ON (profiles.user_id = users.id) AND (profiles.country = ?)

User.joins(:posts)  # INNER JOIN posts ON posts.user_id = users.id
Post.joins(:user)   # INNER JOIN users ON users.id = posts.user_id

User.left_joins(:profile) { (profile.country == "US") & (age > 1) }
# LEFT JOIN profiles ON (profiles.user_id = users.id) AND ((profiles.country = ?) AND (users.age > ?))

User.joins(:posts).count               # counts joined rows: one per post
User.joins(:profile).pluck { {name, profile.country} } # Array({String, String})
User.joins(:posts).find_each { |user| } # yields each user once
```

To join through an association's own associations, name them as values: each step joins on the previous step's
table. Several names join several associations, an array joins several under one step, a named tuple goes a level
deeper, and a step shared by several paths of one call is joined once (here `Author` has a profile and posts, a post
has tags and comments, a comment has votes):

```crystal
Author.joins(posts: :comments)
# INNER JOIN posts ON posts.author_id = authors.id
# INNER JOIN comments ON comments.post_id = posts.id
Author.joins(:profile, :posts)
Author.joins(:profile, posts: [:tags, {comments: :votes}])
Comment.joins(post: :author)           # belongs_to steps too
Author.left_joins(posts: :comments)    # every step a LEFT JOIN
Author.joins(posts: :comments).where("comments.body = ?", "hi")
```

The nested form takes no block and joins `has_one`, `has_many` and `belongs_to` associations (not `many_to_many`).
Each table may appear once in a query, so a path back to a table already joined, by the same call
(`Author.joins(posts: :author)`) or an earlier one (`joins(:posts).joins(posts: :comments)`: write
`joins(posts: :comments)` alone), raises `ArgumentError`. Like any join to many rows, it returns a parent once per
matching row: use `distinct` or `find_each` for each parent once.

## Select Columns

```crystal
rows = User.query
  .where { (age >= 18) & (status == "active") }
  .joins(:profile) { profile.country == "US" }
  .select(:id, :name) # keeps the chain; returns User::Row records
  .order_by(age: :desc)
  .limit(20)
  .to_a               # reads the rows once; the relation keeps them
# SELECT users.id, users.name FROM users INNER JOIN profiles ON ... WHERE ... ORDER BY users.age DESC LIMIT ?

rows.first.name # => "Ada" (String?)
rows.first.age  # => nil: not selected
User.query.select(:name).preload(:posts) # ArgumentError: preload is not supported after a partial select
```

## Mix in Raw SQL

Combine typed conditions with a SQL fragment through `CQL.raw` (bare `raw` does not compile in a model's block); see [Use Raw SQL Fragments Safely](../advanced-sql/raw-fragments.md#use-fragments-on-models-update-and-delete).

## Inspect the Generated Metadata

```crystal
User::Columns               # one typed accessor per column getter, one per association
User.cql_columns            # the User::Columns that where { } runs on
User.cql_column(:name)      # the schema column; ArgumentError listing the columns when unknown
User.cql_column_names       # => [:id, :name, :email, ...]; computed methods are not columns
User.cql_association(:profile) # => {:profiles, ON-condition proc}; ArgumentError when unknown
User::Row                   # the record type of a partial select
```

When a model declares `db_context ..., primary_key: :custom_key`, `Model::Columns`, `Model::Row` and `Model.cql_column_names` expose `custom_key` alongside `id`.

## See Also

- [Filter with Where Clauses](filter-records.md)
- [Build Complex Queries](complex-queries.md)
- [Use Raw SQL Fragments Safely](../advanced-sql/raw-fragments.md)
- [Query JSON and Geospatial Columns](../advanced-sql/json-and-geo-predicates.md)
