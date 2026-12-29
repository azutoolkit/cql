module CQL
  module ActiveRecord
    # Changes to a few attributes that skip validations, callbacks and timestamps: `increment`, `decrement` and
    # `toggle` change the record in memory; their `!` forms and `update_column` / `update_columns` also write those
    # columns, and only those, to the record's row.
    module InPlaceUpdates
      # Adds *by* (default 1) to the numeric attribute *attribute*, in memory only; a nil value counts as 0.
      # Raises `ArgumentError` when the model has no numeric attribute of that name.
      #
      # ```
      # post.increment(:views).views # => 1
      # ```
      def increment(attribute : Symbol, by amount : Int = 1) : self
        step_attribute(attribute, amount)
        self
      end

      # Subtracts *by* (default 1) from the numeric attribute *attribute*, in memory only.
      def decrement(attribute : Symbol, by amount : Int = 1) : self
        increment(attribute, by: -amount.to_i64)
      end

      # Flips the boolean attribute *attribute*, in memory only; a nil value becomes true.
      def toggle(attribute : Symbol) : self
        flip_attribute(attribute)
        self
      end

      # `increment`, then adds *by* to the column in the database in one statement (`views = COALESCE(views, 0) + 1`),
      # so concurrent increments all count. No validations, callbacks, timestamps or optimistic lock (the version
      # column is not moved). Raises for a record that is not saved, and `CQL::RecordNotFound` when its row is gone.
      def increment!(attribute : Symbol, by amount : Int = 1) : self
        counter = amount.to_i64
        in_place("increment!", counter) { [step_attribute(attribute, counter)] }
      end

      # `decrement`, then subtracts *by* in the database in one statement.
      def decrement!(attribute : Symbol, by amount : Int = 1) : self
        increment!(attribute, by: -amount.to_i64)
      end

      # `toggle`, then writes the new value to the column. No validations, callbacks or timestamps.
      def toggle!(attribute : Symbol) : self
        in_place("toggle!") { [flip_attribute(attribute)] }
      end

      # Sets *attribute* and writes it to the row: `update_columns` with one column.
      def update_column(attribute : Symbol, value) : self
        in_place("update_column") do
          assign_attribute(attribute, value, with_primary_key: false)
          [attribute]
        end
      end

      # Sets the given columns and writes them, and only them, to the record's row: no validations, callbacks,
      # timestamps or optimistic lock. Keys are checked against the model's columns when the program compiles. As
      # with `attributes`, a value of another type than the attribute's is not assigned, and the current value is
      # written.
      #
      # ```
      # user.update_columns(name: "Ada", last_seen_at: Time.utc)
      # ```
      def update_columns(**attrs) : self
        CQL::ActiveRecord::ColumnCheck.keys!(self.class, attrs, CQL::ActiveRecord::ColumnCheck::Unjoined)
        in_place("update_columns") do
          attrs.each { |key, value| assign_attribute(key, value, with_primary_key: false) }
          attrs.keys.to_a
        end
      end

      # :ditto:
      def update_columns(attrs : Hash(Symbol, DB::Any)) : self
        in_place("update_columns") do
          attributes(attrs)
          attrs.keys
        end
      end

      private def check_in_place_write!(action : String) : Nil
        check_writable!(action)
        raise CQL::Error.new("#{self.class}##{action} needs a saved record") if _cql_key.nil?
      end

      # Runs the block, which changes the record and answers the column keys it changed, then writes those columns:
      # their values (UUIDs and decimals converted as an insert sends them), or `col = COALESCE(col, 0) + counter`.
      # When anything raises (an unknown column, the primary key, an inexact decimal, a missing row) the record is
      # put back as it was.
      private def in_place(action : String, counter : Int64? = nil, & : -> Array(Symbol)) : self
        check_in_place_write!(action)
        snapshot = dup
        keys = [] of Symbol
        begin
          keys = yield
          raise ArgumentError.new("#{action} needs at least one column") if keys.empty?
          check_in_place_columns!(keys)
          ensure_exact_decimals!(keys)
          if amount = counter
            # by key alone: the record names its row, which a default scope (soft delete) may hide
            persistence_model.update_row!(_cql_key!, &.increment({keys.first => amount}))
          else
            values = attributes.select(keys)
            persistence_model.update_row!(_cql_key!, &.set(values))
          end
        rescue ex
          restore_in_place(snapshot)
          raise ex
        end
        # A rollback undoes the write, so the columns count as changed again
        persistence_schema.on_rollback(&persistence_snapshot)
        mark_columns_saved(keys)
        self
      end

      # A key that is not a column raises `CQL::UnknownColumnError`; the primary key is never written in place.
      private def check_in_place_columns!(keys : Array(Symbol)) : Nil
        table = persistence_model.schema.fetch_table(persistence_model.table, model: self.class.name)
        keys.each do |key|
          raise table.unknown_column(key) unless table.columns.has_key?(key)
          raise ArgumentError.new("#{self.class} does not write its primary key in place") if self.class.primary_key_columns.includes?(key)
        end
      end

      private def restore_in_place(snapshot : self) : Nil
        {% for ivar in @type.instance_vars %}
          @{{ ivar.id }} = snapshot.@{{ ivar.id }}
        {% end %}
      end

      # :nodoc: Overridden by `DirtyTracking`, which takes these columns' values as saved.
      def mark_columns_saved(keys : Array(Symbol)) : Nil
      end

      # Adds *amount* to the numeric attribute *attribute*; returns its column key.
      private def step_attribute(attribute : Symbol, amount : Int) : Symbol
        {% begin %}
          {% numeric = [] of String %}
          case attribute
          {% for ivar in @type.instance_vars %}
            {% field = ivar.annotation(::DB::Field) %}
            {% type = ivar.type.resolve %}
            {% base = type.union? ? type.union_types.reject { |member| member == Nil } : [type] %}
            {% if base.size == 1 && base[0] < ::Number && !(field && field[:ignore]) && !CQL::ActiveRecord::TypedColumns::INTERNAL_GETTERS.includes?(ivar.name.stringify) && ivar.name.stringify != "id" %}
              {% numeric << ivar.name.stringify %}
              when :{{ ivar.name }}
                current = @{{ ivar.name }} || {{ base[0] }}.zero
                {% if base[0].stringify == "BigDecimal" %}
                  @{{ ivar.name }} = current + amount
                {% else %}
                  @{{ ivar.name }} = {{ base[0] }}.new(current + amount)
                {% end %}
                :{{ (field && field[:key] ? field[:key] : ivar.name).id }}
            {% end %}
          {% end %}
          else
            raise ArgumentError.new("#{self.class} has no numeric attribute #{attribute.inspect}. " \
                                    "Numeric attributes: {{ numeric.empty? ? "none".id : numeric.join(", ").id }}")
          end
        {% end %}
      end

      # Flips the boolean attribute *attribute*; returns its column key.
      private def flip_attribute(attribute : Symbol) : Symbol
        {% begin %}
          {% flags = [] of String %}
          case attribute
          {% for ivar in @type.instance_vars %}
            {% field = ivar.annotation(::DB::Field) %}
            {% type = ivar.type.resolve %}
            {% base = type.union? ? type.union_types.reject { |member| member == Nil } : [type] %}
            {% if base.size == 1 && base[0] == ::Bool && !(field && field[:ignore]) && !CQL::ActiveRecord::TypedColumns::INTERNAL_GETTERS.includes?(ivar.name.stringify) %}
              {% flags << ivar.name.stringify %}
              when :{{ ivar.name }}
                @{{ ivar.name }} = !@{{ ivar.name }}
                :{{ (field && field[:key] ? field[:key] : ivar.name).id }}
            {% end %}
          {% end %}
          else
            raise ArgumentError.new("#{self.class} has no boolean attribute #{attribute.inspect}. " \
                                    "Boolean attributes: {{ flags.empty? ? "none".id : flags.join(", ").id }}")
          end
        {% end %}
      end
    end
  end
end
