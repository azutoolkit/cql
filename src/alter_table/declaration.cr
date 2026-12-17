module CQL
  class AlterTable
    # Makes a table's declaration follow a schema change: one rule per `Expression::AlterAction`, used
    # for the changes of a `Schema#alter` block and for their inverses alike. The declaration gets
    # copies, so a snapshot taken before the change keeps the columns as they were.
    #
    # Indexes and foreign keys made by `add_index` and `add_foreign_key` are not recorded in the
    # declaration, so those changes (and `FillNulls`) leave it alone. A dropped column takes the
    # declared indexes, foreign keys and unique constraints that name it along, so the declaration
    # never describes one on a column it no longer has.
    struct Declaration
      def initialize(@table : Table)
      end

      def apply(statement : Expression::AlterTable) : Nil
        apply(statement.action)
      end

      def apply(action : Expression::AlterAction) : Nil
      end

      def apply(action : Expression::AddColumn) : Nil
        declare(action.column)
      end

      def apply(action : Expression::DropColumn) : Nil
        undeclare(action.column_name)
        forget_dependents(action.column_name)
        @table.columns_changed!
      end

      private def forget_dependents(column : String) : Nil
        @table.indexes.reject!(&.keys.any? { |key| key.to_s == column })
        @table.foreign_keys.reject!(&.columns.any? { |key| key.to_s == column })
        @table.unique_constraints.reject!(&.columns.any? { |key| key.to_s == column })
        @table.composite_primary_key = nil if @table.composite_primary_key.try(&.any? { |key| key.to_s == column })
      end

      def apply(action : Expression::RenameColumn) : Nil
        renamed = action.renamed || return
        undeclare(action.old_name)
        declare(renamed)
        @table.composite_primary_key = @table.composite_primary_key.try(&.map { |key| key.to_s == action.old_name ? renamed.name : key })
      end

      def apply(action : Expression::ChangeColumn | Expression::ChangeDefault | Expression::ChangeNull) : Nil
        declare(action.column)
      end

      # The comment changes are statements of their own, so they reach `apply` in a union with
      # `Expression::AlterTable`: each has an overload of its own, which that call finds.
      def apply(action : Expression::ChangeComment) : Nil
        declare(action.column)
      end

      def apply(action : Expression::CommentOnTable) : Nil
        @table.table_comment = action.comment
      end

      def apply(action : Expression::ChangeTableComment) : Nil
        @table.table_comment = action.comment
      end

      def apply(action : Expression::RenameTable) : Nil
        new_name = action.renamed.try(&.table_name) || return
        tables = @table.schema.tables
        # A copy of a declaration is renamed without taking the place of the table the schema holds.
        registered = tables[@table.table_name]?.try(&.same?(@table))
        tables.delete(@table.table_name) if registered
        @table.table_name = new_name
        tables[new_name] = @table if registered
      end

      def apply(action : Expression::AddCheck) : Nil
        @table.check_constraints << action.constraint
      end

      def apply(action : Expression::AddUnique) : Nil
        @table.unique_constraints << action.constraint
      end

      def apply(action : Expression::DropConstraint) : Nil
        case action.kind
        in .check?     then @table.check_constraints.reject! { |check| check.name == action.name }
        in .unique?    then @table.unique_constraints.reject! { |unique| unique.name == action.name }
        in .exclusion? then nil # not recorded in the declaration, like an index added in `schema.alter`
        end
      end

      def apply(action : Expression::RenameIndex) : Nil
        old_name = action.old_name.rpartition('.').last
        @table.indexes.map! do |index|
          next index unless index.index_name == old_name
          renamed = Index.new(index.table, index.keys, index.unique?, action.new_name, index.where)
          follow_index(index, renamed)
          renamed
        end
      end

      # Columns declared with `index: true` point at their index: they follow it to *renamed*.
      private def follow_index(index : Index, renamed : Index) : Nil
        @table.columns.each_value.select(&.index?.try(&.same?(index))).to_a.each do |column|
          declare(column).index = renamed
        end
      end

      # Declares a copy of *column* under its name and returns the copy.
      private def declare(column : BaseColumn) : BaseColumn
        copy = column.dup
        copy.table = @table
        @table.columns[copy.name] = copy
        @table.columns_changed!
        copy
      end

      private def undeclare(column_name : String) : Nil
        @table.columns.reject! { |name, _| name.to_s == column_name }
      end
    end
  end
end
