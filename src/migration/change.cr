require "./reversal"

module CQL
  abstract class BaseMigration
    # Set while `change` is recorded to be rolled back; nil while changes run as they are written.
    @reversal : Reversal? = nil
    # Set inside `suppress_messages`.
    @quiet : Bool = false

    # Applies the migration. Without an `up` of its own, a migration runs `change`.
    def up
      {% if @type.has_method?(:change) %}
        change
      {% else %}
        raise MigrationError.new("#{self.class.name} defines neither change nor up")
      {% end %}
    end

    # Rolls the migration back. Without a `down` of its own, a migration undoes `change`: its changes
    # are recorded without touching the database, then undone last first. A change with no inverse
    # raises `CQL::IrreversibleMigration` before anything runs.
    def down
      {% if @type.has_method?(:change) %}
        undo_recorded { change }
      {% else %}
        raise IrreversibleMigration.new(self.class.name, "define down, or describe the migration in change")
      {% end %}
    end

    # Declares a table with the block of `Schema#table` and creates it. Undone by dropping it.
    #
    # ```
    # create_table :posts do
    #   primary :id, Int64
    #   text :title
    # end
    # ```
    def create_table(name : Symbol, comment : String? = nil, &) : Nil
      table = Table.new(name, schema)
      table.table_comment = comment
      with table yield
      return @reversal.try(&.created(table)) if @reversal

      declare(table, &.create!)
    end

    # Drops a table and forgets its declaration. With a block that defines the table, as for
    # `create_table`, the change can be undone; without one it cannot.
    def drop_table(name : Symbol) : Nil
      if @reversal
        raise IrreversibleMigration.new("drop_table :#{name}", "give the table's definition in a block, as create_table takes it")
      end
      drop_declared(schema.tables[name]? || Table.new(name, schema))
    end

    # :ditto:
    def drop_table(name : Symbol, &) : Nil
      table = Table.new(name, schema)
      with table yield
      return @reversal.try(&.dropped(table)) if @reversal

      drop_declared(schema.tables[name]? || table)
    end

    # Changes a table with the block of `Schema#alter`. Undone by the inverse of each change, last first
    # (see `AlterTable#inverse_statements` for what makes a change reversible).
    #
    # ```
    # change_table :posts do
    #   add_column :slug, String, null: true
    #   remove_column :legacy, Int32, null: true
    # end
    # ```
    def change_table(name : Symbol, &) : Nil
      reversal = @reversal
      return schema.alter_with(name) { |alter_table| with alter_table yield } unless reversal

      alter_table = AlterTable.new(reversal.table(name), schema, reverting: true)
      with alter_table yield
      reversal.altered(name, alter_table)
    end

    # Renames a table: `rename_table` in a `change_table` block of its own.
    def rename_table(table : Symbol, new_name : Symbol) : Nil
      @reversal.try(&.renaming(table, new_name))
      change_table(table) { rename_table(new_name) }
    end

    # Every change of a `change_table` block, with the table first: `add_index :posts, :slug, unique: true`.
    {% for verb in AlterTable.methods.select(&.visibility.==(:public)).reject(&.annotation(Deprecated)).map(&.name).uniq %}
      {% unless %w[initialize statements inverse_statements undo_declaration to_sql rename_table outside_transaction?].includes?(verb.stringify) %}
        # `{{ verb }}` in a `change_table` block of its own.
        def {{ verb }}(table : Symbol, *arguments, **options) : Nil
          change_table(table) { {{ verb }}(*arguments, **options) }
        end
      {% end %}
    {% end %}

    # `add_reference` in a `change_table` block of its own: `add_reference :comments, :post`.
    macro add_reference(table, name, **options)
      change_table({{ table }}) { add_reference({{ name }}, {{ options.double_splat }}) }
    end

    # `remove_reference` in a `change_table` block of its own: `remove_reference :comments, :post`.
    macro remove_reference(table, name, **options)
      change_table({{ table }}) { remove_reference({{ name }}, {{ options.double_splat }}) }
    end

    # Creates the table that joins two others: `posts_tags` (the names in alphabetical order) with
    # `post_id` and `tag_id`, both required, indexed together as unique, each a foreign key. A block adds
    # more to the table (it takes no argument: the table's methods are called bare, as in `create_table`).
    # `table_name:` and `columns:` name what cannot be derived; `type:` is the type of both columns
    # (`Int64` unless given). The unique index serves lookups by the first column; add `index :tag_id`
    # in the block for lookups by the second.
    #
    # ```
    # create_join_table :posts, :tags
    # create_join_table :people, :teams, columns: {:person_id, :team_id} do
    #   timestamps
    # end
    # ```
    macro create_join_table(first, second, *, table_name = nil, columns = nil, type = nil, &block)
      join_table_change(create_table, {{ first }}, {{ second }}, table_name: {{ table_name }}, columns: {{ columns }}, type: {{ type }}) {{ block }}
    end

    # Drops the table `create_join_table` creates. It takes the same arguments and block, which say what
    # the table was, so the change can be reversed.
    #
    # ```
    # drop_join_table :posts, :tags
    # ```
    macro drop_join_table(first, second, *, table_name = nil, columns = nil, type = nil, &block)
      join_table_change(drop_table, {{ first }}, {{ second }}, table_name: {{ table_name }}, columns: {{ columns }}, type: {{ type }}) {{ block }}
    end

    # :nodoc:
    macro join_table_change(verb, first, second, *, table_name, columns, type, &block)
      {% if !columns && first == second %}
        {% first.raise "#{verb.name.gsub(/_table$/, "_join_table")} #{first}, #{second} joins a table to itself: name the two columns with columns:" %}
      {% end %}
      {% if columns %}
        {% keys = columns %}
      {% else %}
        {% keys = "{::CQL::Inflector.join_key(#{first}), ::CQL::Inflector.join_key(#{second})}".id %}
      {% end %}
      %keys = {{ keys }}
      {{ verb }}({% if table_name %}{{ table_name }}{% else %}::CQL::Inflector.join_table({{ first }}, {{ second }}){% end %}) do
        reference_column(%keys[0], references: {{ first }}, type: {{ type || "Int64".id }}, index: false)
        reference_column(%keys[1], references: {{ second }}, type: {{ type || "Int64".id }}, index: false)
        index [%keys[0], %keys[1]], unique: true
        {{ block.body if block }}
      end
    end

    # Runs *sql*. It has no inverse: in a `change` that must roll back, put it in `reversible`.
    def execute(sql : String) : Nil
      if @reversal
        raise IrreversibleMigration.new("execute", "put it in reversible { |dir| dir.up { ... }; dir.down { ... } }")
      end
      schema.exec(sql)
    end

    # What differs by direction: `dir.up` runs when the migration is applied, `dir.down` when it is
    # rolled back, in the place the block has among the other changes.
    #
    # ```
    # reversible do |dir|
    #   dir.up { execute "UPDATE posts SET slug = lower(title)" }
    #   dir.down { }
    # end
    # ```
    def reversible(& : Direction ->) : Nil
      yield Direction.new(self)
    end

    # The receiver of a `reversible` block.
    struct Direction
      def initialize(@migration : BaseMigration)
      end

      def up(&block : ->) : Nil
        @migration.run_direction(block, nil)
      end

      def down(&block : ->) : Nil
        @migration.run_direction(nil, block)
      end
    end

    # Undoes the changes of the block, last first, as a rollback of them would: nothing runs unless every
    # change has an inverse. When the migration itself is rolled back, the block runs as written, at
    # its place among the other changes.
    #
    # ```
    # revert do
    #   add_index :posts, :title
    # end
    # ```
    def revert(&block : ->) : Nil
      reversal = @reversal
      # While the migration is recorded for a rollback the block is a step of it: it runs as written
      # when its turn comes, and recording is over by then.
      return defer(reversal, &block) if reversal
      undo_recorded { block.call }
    end

    # Undoes *migration*: its `down`, or its `change` undone. When this migration is rolled back,
    # *migration* is applied again.
    #
    # ```
    # revert CreateTags
    # ```
    def revert(migration : BaseMigration.class) : Nil
      reversal = @reversal
      return defer(reversal) { nested(migration).up } if reversal
      nested(migration).down
    end

    # *migration* built to say what it says where this one does, or nothing inside `suppress_messages`.
    private def nested(migration : BaseMigration.class) : BaseMigration
      instance = migration.new(schema)
      instance.output = output
      instance.verbose = verbose? && !@quiet
      instance
    end

    # Queues the block as a step of the rollback being recorded. It runs later, as silent as the code
    # around it is now.
    private def defer(reversal : Reversal, &block : ->) : Nil
      quiet = @quiet
      reversal.step { with_quiet(quiet) { block.call } }
    end

    private def with_quiet(quiet : Bool, &)
      previous = @quiet
      @quiet = quiet
      begin
        yield
      ensure
        @quiet = previous
      end
    end

    # Writes `-- message` to the migrator's output (`   -> message` for a *subitem*). While the migration is
    # rolled back through `change`, the line is written when the changes around it are undone.
    #
    # ```
    # say "backfilling slugs"
    # ```
    def say(message : String, subitem : Bool = false) : Nil
      write_line("#{subitem ? "   ->" : "--"} #{message}")
    end

    # Writes a heading for the migration: `== CreatePosts: message ====...`, 75 characters wide.
    def announce(message : String) : Nil
      heading = "== #{self.class.name}: #{message} "
      write_line(heading.ljust(75, '='))
    end

    private def write_line(line : String) : Nil
      return if @quiet || !verbose?
      reversal = @reversal
      return reversal.step { output.puts(line) } if reversal
      output.puts(line)
    end

    # Says *message*, runs the block, then says how long it took, and how many rows when the block returns
    # an integer. Returns what the block returns.
    #
    # The block runs at once, also while a `change` is recorded for a rollback: only the migration verbs in
    # it are recorded. Put a statement of your own in `up`, or in a `dir.up` block:
    #
    # ```
    # reversible do |dir|
    #   dir.up { say_with_time("backfilling slugs") { schema.exec("UPDATE posts SET slug = lower(title)").rows_affected } }
    # end
    # ```
    def say_with_time(message : String, & : -> T) : T forall T
      say(message)
      started = Time.instant
      result = yield
      elapsed = Time.instant - started
      # Timing means nothing while the changes are only recorded for a rollback
      unless @reversal
        say("%.4fs" % elapsed.total_seconds, subitem: true)
        say("#{result} rows", subitem: true) if result.is_a?(Int)
      end
      result
    end

    # Runs the block with `say`, `announce` and `say_with_time` silent, also for what the block queues for
    # a rollback and for a migration it reverts.
    def suppress_messages(&)
      with_quiet(true) { yield }
    end

    # :nodoc:
    def run_direction(forward : Proc(Nil)?, backward : Proc(Nil)?) : Nil
      reversal = @reversal
      return forward.try(&.call) unless reversal
      backward.try { |block| defer(reversal, &block) }
    end

    # Records the changes of the block, then undoes them last first. Nothing runs unless every change
    # has an inverse. The schema's declarations follow each inverse as it runs, and go back with the
    # surrounding transaction when it rolls back.
    private def undo_recorded(&) : Nil
      reversal = Reversal.new(schema)
      @reversal = reversal
      begin
        yield
      ensure
        @reversal = nil
      end
      reversal.undo
    end

    # Registers *table* for the block that creates it; the declaration it replaced comes back when the
    # block raises or the surrounding transaction rolls back.
    private def declare(table : Table, &) : Nil
      name = table.table_name
      previous = schema.tables[name]?
      restore = -> { previous ? (schema.tables[name] = previous) : schema.tables.delete(name) }
      schema.tables[name] = table
      schema.on_rollback(&restore)
      yield table
    rescue error
      restore.try(&.call)
      raise error
    end

    private def drop_declared(table : Table) : Nil
      name = table.table_name
      table.drop!
      schema.tables[name]?.try do |declared|
        schema.on_rollback { schema.tables[name] = declared }
        schema.tables.delete(name)
      end
    end
  end
end
