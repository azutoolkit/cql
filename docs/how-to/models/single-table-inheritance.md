---
description: "Store several model classes in one table, with a column naming each row's class, and read every row as its class."
---

# Use Single-Table Inheritance

Subclasses of a model that calls `single_table_inheritance` share its table. A text column, `type` by default,
holds each row's class name.

## Declare the Hierarchy

```crystal
require "cql"

AppDB = CQL::Schema.define(:app, adapter: CQL::Adapter::SQLite, uri: "sqlite3://./app.db") do
  table :animals do
    primary :id, Int64, auto_increment: true
    text :name
    text :type, null: true
    integer :volume, null: true # used by Dog only
  end
end

class Animal
  include CQL::ActiveRecord::Model(Int64)
  db_context AppDB, :animals

  property name : String = ""
  property type : String?

  single_table_inheritance # or single_table_inheritance :kind

  def initialize(@name : String = "")
  end
end

class Dog < Animal
  property volume : Int32?
end

class Puppy < Dog
end

class Cat < Animal
  def self.sti_name : String
    "cat" # stored instead of "Cat"
  end
end
```

The column needs a `String?` property on the base model: a program that saves a record without one fails to
compile. A subclass may declare more properties, stored in columns of the same table.

## Create and Read Records

```crystal
rex = Dog.create!(name: "rex") # type = "Dog"
Puppy.new("bit").save!        # type = "Puppy"
Cat.create!(name: "tom")      # type = "cat"
Animal.new("generic").save!   # type stays nil

Animal.all.map(&.class)       # => [Dog, Puppy, Cat, Animal]
Dog.all.map(&.name)           # => ["rex", "bit"], WHERE animals.type IN ('Dog', 'Puppy')
Animal.find!(rex.id!).as(Dog).volume
```

Each record read through the hierarchy is built as its row's class: `all`, `find`, `find_by`, `first`, `last`,
`find_each`, `page`, a `has_many` to the base model, `preload` and `eager_load`. A row whose column is nil or empty
reads as the base model. A subclass stores its `sti_name` when it is created or bulk inserted (`insert_all`,
`upsert_all`), unless the record or row already names a class. A row that `upsert_all` updates keeps its class.

A subclass reads and writes only its own rows and its subclasses' rows. This covers its relations, a `has_many`
whose target is the subclass (`delete_all`, `nullify_all`, `ids=`), and the class-level `update_all`, `update_by`,
`delete!`, `delete_by!` and `delete_all`. A relation's `delete_all` and `update_all` keep the filter even after
`unscope(:where)`.

{% hint style="warning" %}
A name no class answers to raises `CQL::SubclassNotFound` when the row is read. Before you rename or remove a class,
change its rows, or keep the old name with `self.sti_name`.
{% endhint %}

## What Builds the Base Class

These reads build every row as the base model, whatever its column holds:

- a relation that selects expressions or aggregates, or that picks its own columns and groups or is `distinct`;
- a query on the table, `AppDB.query.from(:animals).all(Animal)`;
- `Animal.create!(attrs)` on PostgreSQL and CockroachDB, which returns the inserted row as `Animal`. Read it again
  with `find!` to get its class.

`pluck` returns values, not records. A read through a subclass relation after `unscope(:where)` can reach another
class's row, and that raises `CQL::SubclassNotFound`.

## See Also

- [Define a Model](define-model.md)
- [Use Callbacks](use-callbacks.md)
- [Implement Soft Deletes](soft-delete.md)
- [Error Codes](../../reference/error-codes.md)
