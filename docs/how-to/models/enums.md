---
description: "Give a model a Crystal enum property, stored as its name in a text column or its number in an integer column."
---

# Store Enums

A Crystal enum property needs no declaration beyond its type: the column it maps to decides how it is stored.

## Declare the Column and the Property

```crystal
require "cql"

AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :tickets do
    primary :id, Int64, auto_increment: true
    text :title
    integer :priority, default: 5                                          # stored as the number
    enum_column :status, values: %w[open in_review closed], default: "open" # stored as the name
    integer :severity, null: true
  end
end

enum Priority
  Low    = 1
  Normal = 5
  High   = 9
end

enum Status
  Open
  InReview
  Closed
end

enum Severity
  Minor
  Major
end

class Ticket
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :tickets

  property title : String = ""
  property priority : Priority = Priority::Normal
  property status : Status = Status::Open
  property severity : Severity? = nil

  def initialize(@title = "")
  end
end

ticket = Ticket.new("Login fails")
ticket.status = Status::InReview
ticket.save! # priority 5, status "in_review", severity NULL
Ticket.find!(ticket.id.not_nil!).status.in_review? # => true
```

A text column (`text`, `varchar`, `enum_column`) holds the member's name underscored: `Status::InReview` is `"in_review"`, the spelling `enum_column`'s `values:` use. Any other column holds the member's number (`Priority::High` is `9`), as wide as the column. Reading takes either form, so a column can change from one to the other with a data migration. A table the schema does not declare gets the number.

## Query and Write Enum Values

```crystal
Ticket.where(status: Status::Open).all
Ticket.where(status: [Status::Open, Status::InReview]).count
Ticket.where.not(priority: Priority::Low).all
Ticket.where { (priority == Priority::High) & status.in([Status::Open, Status::InReview]) }.all
Ticket.pluck { {title, status} } # => Array({String, Status})

Ticket.create!(title: "Crash", priority: Priority::High)
Ticket.update!(ticket.id.not_nil!, status: Status::Closed)
Ticket.where(status: Status::Closed).update_all(priority: Priority::Low)
```

An enum member is bound as its column stores it in the keyword forms of `where`, `find_by`, `exists?`, `create!`, `update!`, `update_all`, `update_columns`, `create_with`, `insert_all` and `find_or_create_by`, in the typed `where` block and in `schema.update.set`. A `Hash(Symbol, DB::Any)` cannot hold a member: put the stored name or number in it. Crystal's enum methods are the predicates: `ticket.status.closed?`. In a typed block, `<` and `>` compare names alphabetically in a text column and numbers in an integer one.

With dirty tracking, `changes` lists an enum as its stored value (`{:status => {"open", "closed"}}`), and `attributes(...)` takes a member, a stored name or a stored number; a name or number the enum does not have is ignored there, as a value of another type is.

{% hint style="warning" %}
A stored name or number the enum does not have makes the read raise `DB::MappingException` naming the members, so a member removed from the enum must first be migrated out of the rows. A `@[Flags]` enum needs an integer column: its combined members have no single name, and a text column raises `ArgumentError`.
{% endhint %}

## See Also

- [Define a Model](define-model.md)
- [Add Columns](../migrations/add-columns.md)
- [Migration DSL](../../reference/api/migration-dsl.md)
- [Track Changes and Update Only Changed Columns](dirty-tracking.md)
- [Store Exact Decimals](decimals.md)
