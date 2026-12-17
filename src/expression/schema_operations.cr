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

    # The statement that undoes this one, nil when there is nothing to undo.
    def inverse : AlterTable?
      @action.inverse.try { |undo| AlterTable.new(@table, undo) }
    end
  end

  # Schema alteration actions
  abstract class AlterAction
    abstract def accept(visitor : Visitor)

    # The action that undoes this one, nil when there is nothing to undo. Raises
    # `CQL::IrreversibleMigration` when the action was not given what its inverse needs.
    abstract def inverse : AlterAction?
  end

  class AddColumn < AlterAction
    getter column : CQL::BaseColumn

    def initialize(@column : CQL::BaseColumn)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : AlterAction?
      DropColumn.new(@column.name.to_s, self)
    end
  end

  class DropColumn < AlterAction
    getter column_name : String

    # *undo* adds the column back: known only when the column's type was given.
    def initialize(@column_name : String, @undo : AddColumn? = nil)
    end

    def inverse : AlterAction?
      @undo || raise CQL::IrreversibleMigration.new("remove_column :#{@column_name}",
        "give the column's type and options, as in remove_column :#{@column_name}, String, null: true")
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
    getter renamed : CQL::BaseColumn?

    # *renamed* is the column under its new name, which the inverse renames back.
    def initialize(@column : CQL::BaseColumn, @new_name : String, @renamed : CQL::BaseColumn? = nil)
      @old_name = @column.name.to_s
      @table_name = @column.table.not_nil!.table_name.to_s
    end

    def inverse : AlterAction?
      renamed = @renamed || raise CQL::IrreversibleMigration.new("rename_column :#{@old_name}, :#{@new_name}", "the renamed column is not known")
      RenameColumn.new(renamed, @old_name, @column)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class ChangeColumn < AlterAction
    getter column : CQL::BaseColumn
    getter type : CQL::Any
    getter table_name : String

    # *previous* and *previous_type* are the column before the change, known only when `from:` was given.
    def initialize(@column : CQL::BaseColumn, @type : CQL::Any, @previous : CQL::BaseColumn? = nil, @previous_type : CQL::Any? = nil)
      @table_name = @column.table.not_nil!.table_name.to_s
    end

    def inverse : AlterAction?
      previous, previous_type = @previous, @previous_type
      unless previous && previous_type
        raise CQL::IrreversibleMigration.new("change_column :#{@column.name}",
          "give the type it had, as in change_column :#{@column.name}, #{@type}, from: Int32")
      end
      ChangeColumn.new(previous, previous_type, @column, @type)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class RenameTable < AlterAction
    getter table : CQL::Table
    getter new_name : String
    getter renamed : CQL::Table?

    # *renamed* is the table under its new name, which the inverse renames back.
    def initialize(@table : CQL::Table, @new_name : String, @renamed : CQL::Table? = nil)
    end

    def inverse : AlterAction?
      renamed = @renamed || raise CQL::IrreversibleMigration.new("rename_table :#{@new_name}", "the renamed table is not known")
      RenameTable.new(renamed, @table.table_name.to_s, @table)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class AddForeignKey < AlterAction
    getter fk : CQL::ForeignKey

    # False adds the key without checking the rows the table holds (`NOT VALID`).
    getter? validate : Bool

    def initialize(@fk : CQL::ForeignKey, @validate : Bool = true)
    end

    def inverse : AlterAction?
      DropForeignKey.new(@fk.constraint_name, @fk.table.table_name.to_s, self)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class DropForeignKey < AlterAction
    getter fk : String
    getter table : String

    # *undo* adds the key back: known only when its columns and referenced table were given.
    def initialize(@fk : String, @table : String, @undo : AddForeignKey? = nil)
    end

    def inverse : AlterAction?
      @undo || raise CQL::IrreversibleMigration.new("remove_foreign_key :#{@fk}",
        "give its columns and the table it references, as in remove_foreign_key :#{@fk}, columns: :user_id, references: :users")
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # ALTER TABLE ... ADD CONSTRAINT ... CHECK (...)
  class AddCheck < AlterAction
    getter constraint : CQL::CheckConstraint

    # False adds the check without checking the rows the table holds (`NOT VALID`).
    getter? validate : Bool

    def initialize(@constraint : CQL::CheckConstraint, @validate : Bool = true)
    end

    def inverse : AlterAction?
      DropConstraint.new(@constraint.name.to_s, CQL::ConstraintKind::Check, self)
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

    def inverse : AlterAction?
      DropConstraint.new(@constraint.name.to_s, CQL::ConstraintKind::Unique, self)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Drops a check or unique constraint by name.
  class DropConstraint < AlterAction
    getter name : String
    getter kind : CQL::ConstraintKind

    # *undo* adds the constraint back: known only when its condition, columns or definition were given.
    def initialize(@name : String, @kind : CQL::ConstraintKind, @undo : (AddCheck | AddUnique | AddExclusion)? = nil)
    end

    def inverse : AlterAction?
      @undo || raise CQL::IrreversibleMigration.new("#{verb} name: :#{@name}", "give #{missing}")
    end

    private def verb : String
      case @kind
      in .check?     then "remove_check"
      in .unique?    then "remove_unique"
      in .exclusion? then "remove_exclusion"
      end
    end

    # What the call must say for the constraint to be added back.
    private def missing : String
      case @kind
      in .check?     then "its condition, as in remove_check \"price > 0\", name: :#{@name}"
      in .unique?    then "its columns, as in remove_unique [:a, :b], name: :#{@name}"
      in .exclusion? then "its definition, as in remove_exclusion \"USING gist (room WITH =)\", name: :#{@name}"
      end
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # ALTER TABLE ... ADD CONSTRAINT ... EXCLUDE ...
  class AddExclusion < AlterAction
    getter constraint : CQL::ExclusionConstraint

    def initialize(@constraint : CQL::ExclusionConstraint)
    end

    def inverse : AlterAction?
      DropConstraint.new(@constraint.name, CQL::ConstraintKind::Exclusion, self)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # ALTER TABLE ... VALIDATE CONSTRAINT: checks the rows of a constraint added with `validate: false`.
  # Nothing undoes it: the constraint stays, checked.
  class ValidateConstraint < AlterAction
    getter name : String

    def initialize(@name : String)
    end

    def inverse : AlterAction?
      nil
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Sets or drops a column's default: *column* is the column as it is declared after the change.
  class ChangeDefault < AlterAction
    getter column : CQL::BaseColumn

    # *previous* is the default before the change, known only when *reversible* (`from:` was given).
    def initialize(@column : CQL::BaseColumn, @previous : DB::Any = nil, @reversible : Bool = false)
    end

    def inverse : AlterAction?
      unless @reversible
        raise CQL::IrreversibleMigration.new("change_default :#{@column.name}",
          "give the default it had, as in change_default :#{@column.name}, from: nil, to: #{@column.default.inspect}")
      end
      ChangeDefault.new(@column.with_default(@previous), @column.default, true)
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

    def inverse : AlterAction?
      ChangeNull.new(@column.with_null(!@column.null?))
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

    # The rows that were filled are not told apart afterwards, so they keep the value.
    def inverse : AlterAction?
      nil
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Sets the comment of *column* (nil removes it), on the dialects that keep comments in a statement of
  # their own; the others carry the comment in the column's definition, or keep none.
  class CommentOnColumn < AlterAction
    getter table : CQL::Table
    getter column : CQL::BaseColumn
    getter comment : String?

    def initialize(@table : CQL::Table, @column : CQL::BaseColumn, @comment : String?, @previous : String? = nil)
    end

    def inverse : AlterAction?
      CommentOnColumn.new(@table, @column, @previous, @comment)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Changes a column's comment: *column* is the column as it is declared after the change.
  class ChangeComment < AlterAction
    getter table : CQL::Table
    getter column : CQL::BaseColumn

    # *previous* is the comment before the change, known only when *reversible* (`from:` was given).
    def initialize(@table : CQL::Table, @column : CQL::BaseColumn, @previous : String? = nil, @reversible : Bool = false)
    end

    def inverse : AlterAction?
      unless @reversible
        raise CQL::IrreversibleMigration.new("change_comment :#{@column.name}",
          "give the comment it had, as in change_comment :#{@column.name}, #{@column.comment.inspect}, from: nil")
      end
      ChangeComment.new(@table, @column.with_comment(@previous), @column.comment, true)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Sets the comment of a table that was just created, on the dialects that keep comments apart from the
  # definition. `ChangeTableComment` is the one for a table that exists.
  class CommentOnTable < AlterAction
    getter table : CQL::Table
    getter comment : String?

    def initialize(@table : CQL::Table, @comment : String?, @previous : String? = nil)
    end

    def inverse : AlterAction?
      CommentOnTable.new(@table, @previous, @comment)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  # Changes the comment of an existing table (nil removes it).
  class ChangeTableComment < AlterAction
    getter table : CQL::Table
    getter comment : String?

    # *previous* is the comment before the change, known only when *reversible* (`from:` was given).
    def initialize(@table : CQL::Table, @comment : String?, @previous : String? = nil, @reversible : Bool = false)
    end

    def inverse : AlterAction?
      unless @reversible
        raise CQL::IrreversibleMigration.new("change_table_comment",
          "give the comment the table had, as in change_table_comment #{@comment.inspect}, from: nil")
      end
      ChangeTableComment.new(@table, @previous, @comment, true)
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

    # The index keeps its schema: the inverse renames `schema.new_name` back to the bare old name.
    def inverse : AlterAction?
      qualifier, dot, bare = @old_name.rpartition('.')
      RenameIndex.new(@table, "#{qualifier}#{dot}#{@new_name}", bare)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  alias AddIndex = CreateIndex

  class CreateIndex < AlterAction
    getter index : CQL::Index
    getter? if_not_exists : Bool
    # Built without blocking writes, where the database has a word for it.
    getter? concurrently : Bool

    def initialize(@index : CQL::Index, @if_not_exists : Bool = false, @concurrently : Bool = false)
    end

    def inverse : AlterAction?
      DropIndex.new(@index, self, concurrently: @concurrently)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end

  class DropIndex < AlterAction
    getter index : CQL::Index
    getter? concurrently : Bool

    # *undo* creates the index again: known only when its columns were given.
    def initialize(@index : CQL::Index, @undo : CreateIndex? = nil, @concurrently : Bool = false)
    end

    def inverse : AlterAction?
      @undo || raise CQL::IrreversibleMigration.new("remove_index name: #{@index.index_name.inspect}",
        "give its columns, as in remove_index :email, name: #{@index.index_name.inspect}")
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end
  end
end

module Expression
  # A change to the database that is not a change to a table: a view, a type, an extension, a namespace.
  abstract class DatabaseAction < Node
    # A view's query without the space and semicolons that close it, nil when nothing is left.
    def self.view_query(query : String?) : String?
      query.try(&.strip.sub(/[;\s]+\z/, "").presence)
    end

    # The action that undoes this one, nil when there is nothing to undo. Raises
    # `CQL::IrreversibleMigration` when the action was not given what its inverse needs.
    abstract def inverse : DatabaseAction?
  end

  # `CREATE VIEW` and `CREATE MATERIALIZED VIEW`. The query is SQL written by the schema's author and goes
  # into the statement as it is.
  class CreateView < DatabaseAction
    getter name : String
    getter query : String
    getter? materialized : Bool
    getter? or_replace : Bool
    getter? with_data : Bool

    def initialize(@name : String, query : String, *, @materialized : Bool = false, @or_replace : Bool = false,
                   @with_data : Bool = true)
      @query = DatabaseAction.view_query(query) ||
               raise ArgumentError.new("#{verb} :#{@name} needs the view's query, and got an empty one")
      if @materialized && @or_replace
        raise ArgumentError.new("or_replace: does not apply to the materialized view #{@name}: drop it and create it again")
      end
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      if or_replace?
        raise CQL::IrreversibleMigration.new("#{verb} :#{@name}, or_replace: true",
          "the definition it replaced is not known. Put it in reversible { |dir| ... } with both definitions")
      end
      DropView.new(@name, @query, materialized: @materialized, with_data: @with_data)
    end

    private def verb : String
      @materialized ? "create_materialized_view" : "create_view"
    end
  end

  # `DROP VIEW` and `DROP MATERIALIZED VIEW`. The query is what the view was, for the inverse.
  class DropView < DatabaseAction
    getter name : String
    getter query : String?
    getter? materialized : Bool
    getter? with_data : Bool

    def initialize(@name : String, query : String? = nil, *, @materialized : Bool = false, @with_data : Bool = true)
      @query = DatabaseAction.view_query(query)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      verb = @materialized ? "drop_materialized_view" : "drop_view"
      query = @query || raise CQL::IrreversibleMigration.new("#{verb} :#{@name}",
        "give it the view's query, #{verb} :#{@name}, \"SELECT ...\", so that it can be created again")
      CreateView.new(@name, query, materialized: @materialized, with_data: @with_data)
    end
  end

  # `REFRESH MATERIALIZED VIEW`. Undoing it does nothing: the rows it read are not kept anywhere.
  class RefreshMaterializedView < DatabaseAction
    getter name : String
    getter? concurrently : Bool

    def initialize(@name : String, *, @concurrently : Bool = false)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      nil
    end
  end

  # `CREATE TYPE ... AS ENUM`: a type that holds one of *values*, in that order.
  class CreateEnum < DatabaseAction
    getter name : String
    getter values : Array(String)

    def initialize(@name : String, values : Array(String))
      repeated = values.find { |value| values.count(value) > 1 }
      raise ArgumentError.new("create_enum :#{@name} holds #{repeated.inspect} twice") if repeated
      raise ArgumentError.new("create_enum :#{@name} holds an empty value, which PostgreSQL refuses") if values.includes?("")
      @values = values.dup
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      DropEnum.new(@name, @values)
    end
  end

  # `DROP TYPE`. The values are what the type held, for the inverse.
  class DropEnum < DatabaseAction
    getter name : String
    getter values : Array(String)?

    def initialize(@name : String, @values : Array(String)? = nil)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      values = @values || raise CQL::IrreversibleMigration.new("drop_enum :#{@name}",
        "give it the type's values, drop_enum :#{@name}, %w[...], so that it can be created again")
      CreateEnum.new(@name, values)
    end
  end

  # `ALTER TYPE ... ADD VALUE`, at the end or beside a value the type holds. No database removes a value.
  class AddEnumValue < DatabaseAction
    getter name : String
    getter value : String
    getter before : String?
    getter after : String?

    def initialize(@name : String, @value : String, *, @before : String? = nil, @after : String? = nil)
      return unless @before && @after
      raise ArgumentError.new("add_enum_value :#{@name}, #{@value.inspect} takes before: or after:, not both")
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      raise CQL::IrreversibleMigration.new("add_enum_value :#{@name}, #{@value.inspect}",
        "a value cannot be taken out of an enum type. Put it in reversible { |dir| ... } with a dir.down that " \
        "does nothing, or drops the type and creates it again without the value")
    end
  end

  # `ALTER TYPE ... RENAME VALUE`.
  class RenameEnumValue < DatabaseAction
    getter name : String
    getter from : String
    getter to : String

    def initialize(@name : String, @from : String, @to : String)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      RenameEnumValue.new(@name, @to, @from)
    end
  end

  # `CREATE EXTENSION IF NOT EXISTS`: enabling an extension that is enabled changes nothing.
  class EnableExtension < DatabaseAction
    # An extension's name may hold a hyphen (`uuid-ossp`), so it is always written quoted.
    NAME = /\A[A-Za-z_][A-Za-z0-9_-]{0,62}\z/

    getter name : String

    def initialize(@name : String)
      EnableExtension.validate!(@name)
    end

    def self.validate!(name : String) : String
      return name if name.matches?(NAME)
      raise ArgumentError.new("Invalid extension name: #{name.inspect}. It holds letters, digits, underscores and hyphens, and starts with a letter or an underscore.")
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      DisableExtension.new(@name)
    end
  end

  # `DROP EXTENSION IF EXISTS`, without `CASCADE`: the database refuses while something uses the extension.
  class DisableExtension < DatabaseAction
    getter name : String

    def initialize(@name : String)
      EnableExtension.validate!(@name)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      EnableExtension.new(@name)
    end
  end

  # `CREATE SCHEMA`: a namespace for tables, types and views.
  class CreateNamespace < DatabaseAction
    getter name : String

    def initialize(@name : String)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      DropNamespace.new(@name)
    end
  end

  # `DROP SCHEMA`, without `CASCADE`: the database refuses a namespace that still holds something.
  class DropNamespace < DatabaseAction
    getter name : String

    def initialize(@name : String)
    end

    def accept(visitor : Visitor)
      visitor.visit(self)
    end

    def inverse : DatabaseAction?
      CreateNamespace.new(@name)
    end
  end
end
