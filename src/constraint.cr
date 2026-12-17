module CQL
  # The constraints `schema.alter` adds and drops by name; a dialect may drop each kind its own way.
  enum ConstraintKind
    Check
    Unique
    Exclusion
  end

  # Represents a UNIQUE constraint on one or more columns.
  struct UniqueConstraint
    property columns : Array(Symbol)
    property name : String?

    def initialize(@columns : Array(Symbol), @name : String? = nil)
    end
  end

  # An EXCLUDE constraint (PostgreSQL): *definition* is what follows `EXCLUDE`, such as
  # `USING gist (room WITH =, during WITH &&)`.
  struct ExclusionConstraint
    property definition : String
    property name : String

    def initialize(@definition : String, @name : String)
    end
  end

  # Represents a CHECK constraint with a custom condition.
  struct CheckConstraint
    property condition : String
    property name : String?

    def initialize(@condition : String, @name : String? = nil)
    end
  end
end
