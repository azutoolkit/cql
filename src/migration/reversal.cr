module CQL
  abstract class BaseMigration
    # :nodoc:
    # The rollback of a `change`, and a `revert` block when it is applied: the changes are recorded on copies of
    # the table declarations, without touching the database or the schema, and `undo` then runs their inverses,
    # last change first.
    #
    # The schema is read as the migration left it, which is what it holds when a rollback starts. A table
    # the `change` creates is recorded from its block; any other is a copy of the schema's declaration.
    class Reversal
      @tables = {} of Symbol => Table
      @steps = [] of ->

      def initialize(@schema : Schema)
      end

      # The recorded declaration of *name*: as earlier changes of the `change` left it, or the schema's.
      def table(name : Symbol) : Table
        @tables[name] ||= @schema.tables[name]?.try(&.copy_declaration(@schema)) || raise Schema::Error.new(
          "Table '#{name}' not found. A rollback, and a revert, read the schema as the changes left it: declare the " \
          "table in the schema. They cannot find a table that a change_table block or a later change of the same " \
          "migration renames or drops: rename with rename_table :old, :new on its own, split the migration, or " \
          "define up and down")
      end

      # Before `rename_table old_name, new_name` is recorded: the schema declares the table under
      # *new_name* already, so the recording starts from that declaration under the name it had.
      def renaming(old_name : Symbol, new_name : Symbol) : Nil
        return if @tables.has_key?(old_name) || @tables.has_key?(new_name) || @schema.tables.has_key?(old_name)
        @schema.tables[new_name]?.try do |declared|
          previous = declared.copy_declaration(@schema)
          previous.table_name = old_name
          @tables[old_name] = previous
        end
      end

      def created(table : Table) : Nil
        name = table.table_name
        @tables[name] = table.copy_declaration(@schema)
        @steps << -> do
          table.drop!
          forget(name)
        end
      end

      def dropped(table : Table) : Nil
        name = table.table_name
        @tables.delete(name)
        @steps << -> { recreate(table) }
      end

      # Records the block *alter_table* collected on the recorded declaration of *name*. Raises
      # `CQL::IrreversibleMigration` when one of its changes has no inverse.
      def altered(name : Symbol, alter_table : AlterTable) : Nil
        statements = alter_table.inverse_statements(@schema.new_generator)
        outside = alter_table.outside_transaction?(@schema.dialect)
        # Refused now, before any step runs, not when this one's turn comes
        @schema.require_no_transaction!("a concurrent index change") if outside
        current = follow_rename(name)
        @steps << -> do
          # A concurrent index change takes no transaction; everything else runs as before, through `Schema#exec`.
          outside ? @schema.run_ddl(statements, true) : @schema.ddl_transaction { statements.each { |sql| @schema.exec(sql) } }
          @schema.tables[current]?.try do |declared|
            @schema.on_rollback(&declared.declaration_snapshot)
            alter_table.undo_declaration(declared)
          end
        end
      end

      def step(&block : ->) : Nil
        @steps << block
      end

      def undo : Nil
        @steps.reverse_each(&.call)
      end

      # The name the block left the table with, under which later changes find it.
      private def follow_rename(name : Symbol) : Symbol
        table = @tables[name]
        current = table.table_name
        unless current == name
          @tables.delete(name)
          @tables[current] = table
        end
        current
      end

      # `create!` registers a table the schema does not declare: what the schema held before comes back
      # when it fails or the surrounding transaction rolls back.
      private def recreate(table : Table) : Nil
        name = table.table_name
        previous = @schema.tables[name]?
        restore = -> { previous ? (@schema.tables[name] = previous) : @schema.tables.delete(name) }
        begin
          table.create!
        rescue error
          restore.call
          raise error
        end
        @schema.on_rollback(&restore)
        @schema.tables[name] = table
      end

      private def forget(name : Symbol) : Nil
        @schema.tables[name]?.try do |declared|
          @schema.on_rollback { @schema.tables[name] = declared }
          @schema.tables.delete(name)
        end
      end
    end
  end
end
