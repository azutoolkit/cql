require "./base_expression"

module Expression
  # Schema operations - optimized implementations
  class CreateTable < Node
    getter table : CQL::Table

    def initialize(@table : CQL::Table)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class DropTable < Node
    getter table : CQL::Table

    def initialize(@table : CQL::Table)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class TruncateTable < Node
    getter table : CQL::Table

    def initialize(@table : CQL::Table)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class AlterTable < Node
    getter table : CQL::Table
    getter action : AlterAction

    def initialize(@table : CQL::Table, @action : AlterAction)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Schema alteration actions
  abstract class AlterAction
    abstract def accept(visitor : Visitor)
  end

  class AddColumn < AlterAction
    getter column : CQL::BaseColumn

    def initialize(@column : CQL::BaseColumn)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class DropColumn < AlterAction
    getter column_name : String

    def initialize(@column_name : String)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class RenameColumn < AlterAction
    getter column : CQL::BaseColumn
    getter new_name : String
    getter old_name : String
    getter table_name : String

    def initialize(@column : CQL::BaseColumn, @new_name : String)
      @old_name = @column.name.to_s
      @table_name = @column.table.not_nil!.table_name.to_s
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class ChangeColumn < AlterAction
    getter column : CQL::BaseColumn
    getter type : CQL::Any
    getter table_name : String

    def initialize(@column : CQL::BaseColumn, @type : CQL::Any)
      @table_name = @column.table.not_nil!.table_name.to_s
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class RenameTable < AlterAction
    getter table : CQL::Table
    getter new_name : String

    def initialize(@table : CQL::Table, @new_name : String)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class AddForeignKey < AlterAction
    getter fk : CQL::ForeignKey

    def initialize(@fk : CQL::ForeignKey)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class DropForeignKey < AlterAction
    getter fk : String
    getter table : String

    def initialize(@fk : String, @table : String)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # ALTER TABLE ... ADD CONSTRAINT ... CHECK (...)
  class AddCheck < AlterAction
    getter constraint : CQL::CheckConstraint

    def initialize(@constraint : CQL::CheckConstraint)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # ALTER TABLE ... ADD CONSTRAINT ... UNIQUE (...)
  class AddUnique < AlterAction
    getter constraint : CQL::UniqueConstraint

    def initialize(@constraint : CQL::UniqueConstraint)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Drops a check or unique constraint by name.
  class DropConstraint < AlterAction
    getter name : String
    getter kind : CQL::ConstraintKind

    def initialize(@name : String, @kind : CQL::ConstraintKind)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Sets or drops a column's default: *column* is the column as it is declared after the change.
  class ChangeDefault < AlterAction
    getter column : CQL::BaseColumn

    def initialize(@column : CQL::BaseColumn)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Allows or refuses NULL in a column: *column* is the column as it is declared after the change.
  class ChangeNull < AlterAction
    getter column : CQL::BaseColumn

    def initialize(@column : CQL::BaseColumn)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Gives the rows whose *column* is NULL a value, so the column can then refuse NULL.
  class FillNulls < AlterAction
    getter table : CQL::Table
    getter column : CQL::BaseColumn
    getter value : DB::Any

    def initialize(@table : CQL::Table, @column : CQL::BaseColumn, @value : DB::Any)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class RenameIndex < AlterAction
    getter table : CQL::Table
    getter old_name : String
    getter new_name : String

    def initialize(@table : CQL::Table, @old_name : String, @new_name : String)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  alias AddIndex = CreateIndex

  class CreateIndex < AlterAction
    getter index : CQL::Index
    getter? if_not_exists : Bool

    def initialize(@index : CQL::Index, @if_not_exists : Bool = false)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class DropIndex < AlterAction
    getter index : CQL::Index

    def initialize(@index : CQL::Index)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end
end
