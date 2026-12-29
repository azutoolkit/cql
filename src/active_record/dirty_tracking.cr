module CQL
  module ActiveRecord
    # Opt-in change tracking. A record remembers its column values as last loaded or saved,
    # reports what changed since, and `update!`/`save` send only the changed columns: a
    # column another writer changed meanwhile is left alone, and a record with no changes
    # sends no UPDATE (and keeps its `updated_at`). Callbacks still run.
    #
    # Include it after `CQL::ActiveRecord::Model`:
    #
    # ```
    # class Profile
    #   include CQL::ActiveRecord::Model(Int64)
    #   include CQL::ActiveRecord::DirtyTracking
    #   db_context AcmeDB, :users
    #
    #   property name : String
    #   property updated_at : Time?
    #
    #   def initialize(@name : String)
    #   end
    # end
    #
    # profile = Profile.find_by!(name: "Ada")
    # profile.name = "Ada Lovelace"
    # profile.changes # => {:name => {"Ada", "Ada Lovelace"}}
    # profile.save    # UPDATE users SET name = ?, updated_at = ? WHERE users.id = ?
    # ```
    #
    # Changes are found by comparing values, so assignments through setters, `attributes`
    # and instance variables all count. A record that was never loaded or saved counts
    # every attribute as changed.
    module DirtyTracking
      macro included
        \{% unless @type.has_constant?(:CQL_PRIMARY_KEY_TYPE) %}
          \{% raise "#{@type}: include CQL::ActiveRecord::Model(Pk) before CQL::ActiveRecord::DirtyTracking (included first, Model's save and update! replace its overrides)" %}
        \{% end %}

        @[DB::Field(ignore: true)]
        @persisted_attributes : Hash(Symbol, DB::Any)? = nil

        # What the last `save` (or `update!`, `create!`) wrote: see `saved_changes`.
        @[DB::Field(ignore: true)]
        @[JSON::Field(ignore: true)]
        @[YAML::Field(ignore: true)]
        @cql_saved_changes : Hash(Symbol, {DB::Any, DB::Any})? = nil

        # `save` found nothing to stamp, so a change a later callback makes is stamped on update.
        @[DB::Field(ignore: true)]
        @stamp_on_update : Bool = false

        # A loaded record starts clean. Not an `initialize`: one defined here would have to set every
        # non-nilable property of the model itself.
        def self.new(rs : ::DB::ResultSet)
          record = previous_def
          record.clear_changes!
          record
        end

        # Sends only the changed columns, and nothing when no column changed. A rollback makes them unsaved again.
        def self.update!(record : self)
          record.check_writable!("update")
          changed = record.without_shard_key(record.without_counter_caches(record.without_generated(record.changed_columns)))
          record.ensure_exact_decimals!(changed.keys)
          record.stamp_deferred_update(changed)
          # Registered even when nothing is written, so a rollback also puts back the previous save's changes
          record.persistence_schema.on_rollback(&record.persistence_snapshot)
          unless changed.empty?
            cql_update_writing_parents(record.persistence_model.binding, record._cql_key!, changed) do
              record.persistence_model.update_row!(record._cql_key!, &.set(changed))
            end
          end
          record.clear_changes!
          record
        end

        # Clean once inserted, before the after_create/after_save callbacks run, so what they
        # change is still saved by the next `save`.
        def self.create!(record : self) : self
          previous_def.tap(&.clear_changes!)
        end

        def reload!
          previous_def.tap do
            clear_changes!
            @cql_saved_changes = nil
          end
        end

        # Keeps what the write in the block changed as `saved_changes`, then takes the current values as saved.
        private def saving_changes(&) : Nil
          before = @persisted_attributes
          yield
          saved = changes_since(before).reject { |_, (old, new)| old == new }
          # Copied, so changing a byte slice in place later does not change what the save wrote
          @cql_saved_changes = saved.transform_values { |(old, new)| {old, new.is_a?(Bytes) ? new.dup : new} }
          clear_changes!
        end

        # The touched columns are already stored, so they are not changes; other pending changes stay.
        def touch(*fields, time : Time = Time.utc)
          previous_def.tap do |touched|
            persisted = @persisted_attributes
            next unless touched && persisted
            persistence_schema.on_rollback(&persistence_snapshot)
            persisted = persisted.dup
            (fields.empty? ? {:updated_at} : fields).each { |name| persisted[name] = time.as(DB::Any) }
            @persisted_attributes = persisted
          end
        end

        # :nodoc:
        # Also puts back the saved values and the previous save's changes, so a record whose insert rolled back
        # counts its attributes as changed.
        protected def persistence_snapshot : ->
          restore_id, persisted, saved = previous_def, @persisted_attributes, @cql_saved_changes
          -> { restore_id.call; @persisted_attributes = persisted; @cql_saved_changes = saved; nil }
        end

        # A record with nothing to save is not stamped, so its UPDATE can be skipped; a callback
        # that then changes it gets its stamp in `update!`.
        private def set_timestamps!
          @stamp_on_update = !new_record? && !changed?
          previous_def unless @stamp_on_update
        end

        # :nodoc:
        # Consumes the flag `set_timestamps!` left, stamping `updated_at` into *changed* (and the
        # record) when this `save` found nothing to stamp but its callbacks changed something.
        def stamp_deferred_update(changed : Hash(Symbol, DB::Any)) : Nil
          deferred, @stamp_on_update = @stamp_on_update, false
          return unless deferred
          return if changed.empty? || changed.has_key?(:updated_at) || !has_timestamp_column?(:updated_at)
          stamp = {:updated_at => Time.utc.as(DB::Any)}
          attributes(stamp)
          changed.merge!(stamp)
        end
      end

      # Whether any attribute differs from its last loaded or saved value.
      def changed? : Bool
        original = @persisted_attributes
        return true unless original
        attributes != original
      end

      def attribute_changed?(name : Symbol) : Bool
        original = @persisted_attributes
        return true unless original
        attributes[name]? != original[name]?
      end

      # Each changed attribute with its `{old, new}` values (`old` is nil for a record never
      # loaded or saved).
      def changes : Hash(Symbol, {DB::Any, DB::Any})
        changes_since(@persisted_attributes)
      end

      # :ditto:
      def changes_to_save : Hash(Symbol, {DB::Any, DB::Any})
        changes
      end

      # Same as `changed?`.
      def has_changes_to_save? : Bool
        changed?
      end

      # Whether the next `save` writes *name*. Raises `ArgumentError` for a name the model has no attribute for.
      def will_save_change_to?(name : Symbol) : Bool
        check_attribute_name!(name)
        attribute_changed?(name)
      end

      # The `{old, new}` values the next `save` writes for *name*, or nil when it is unchanged.
      def attribute_change_to_be_saved(name : Symbol) : {DB::Any, DB::Any}?
        check_attribute_name!(name)
        changes[name]?
      end

      # The value of *name* as last loaded or saved (nil for a record never loaded or saved).
      def attribute_in_database(name : Symbol) : DB::Any
        check_attribute_name!(name)
        @persisted_attributes.try(&.[name]?)
      end

      # :ditto:
      def attribute_was(name : Symbol) : DB::Any
        attribute_in_database(name)
      end

      # Each attribute the last `save`, `update!` or `create!` wrote with a new value, as `{old, new}` (`old` is
      # nil on an insert). Empty before the first save, after a save that changed nothing, and after `reload!`.
      # A write in place (`increment!`, `update_columns`) leaves it as it is.
      def saved_changes : Hash(Symbol, {DB::Any, DB::Any})
        @cql_saved_changes.try(&.dup) || {} of Symbol => {DB::Any, DB::Any}
      end

      # Whether the last save changed anything.
      def saved_changes? : Bool
        @cql_saved_changes.try { |saved| !saved.empty? } || false
      end

      # Whether the last save changed *name*.
      def saved_change_to?(name : Symbol) : Bool
        !saved_change(name).nil?
      end

      # The `{old, new}` values the last save wrote for *name*, or nil when it did not change it.
      def saved_change(name : Symbol) : {DB::Any, DB::Any}?
        check_attribute_name!(name)
        @cql_saved_changes.try(&.[name]?)
      end

      # The value *name* had before the last save: the old value when that save changed it, else the value
      # as last loaded or saved.
      def attribute_before_last_save(name : Symbol) : DB::Any
        if change = saved_change(name)
          change[0]
        else
          @persisted_attributes.try(&.[name]?)
        end
      end

      # Puts back every attribute's value as last loaded or saved (never the primary key). Raises
      # `ArgumentError` for a record never loaded or saved: it has no such values.
      def restore_attributes : Nil
        restore_attributes_from(saved_values_to_restore, nil)
      end

      # Puts back the value of each of *names* as last loaded or saved; other attributes keep their changes.
      def restore_attributes(*names : Symbol) : Nil
        names.each { |name| check_attribute_name!(name) }
        restore_attributes_from(saved_values_to_restore, names)
      end

      # Forgets the pending changes (the current values count as saved) and the last save's changes.
      def clear_changes_information : Nil
        clear_changes!
        @cql_saved_changes = nil
      end

      # The changed columns and their new values, as an UPDATE sets them (never a one-column primary key).
      def changed_columns : Hash(Symbol, DB::Any)
        changes.each_with_object({} of Symbol => DB::Any) do |(name, (_, value)), columns|
          # A composite key's columns are written, which moves the row to the new key
          columns[name] = value if self.class.composite_primary_key? || name != self.class.primary_key_column
        end
      end

      # :nodoc: Takes the current values of *keys* as saved (`update_columns`, `increment!`, `toggle!`).
      def mark_columns_saved(keys : Array(Symbol)) : Nil
        # A copy: a snapshot taken for a rollback holds the hash as it was
        saved = (@persisted_attributes || return).dup
        current = attributes
        keys.each do |key|
          value = current[key]?
          saved[key] = value.is_a?(Bytes) ? value.dup : value
        end
        @persisted_attributes = saved
      end

      private def changes_since(original : Hash(Symbol, DB::Any)?) : Hash(Symbol, {DB::Any, DB::Any})
        result = {} of Symbol => {DB::Any, DB::Any}
        attributes.each do |name, value|
          old = original.try(&.[name]?)
          result[name] = {old, value} if original.nil? || old != value
        end
        result
      end

      private def saved_values_to_restore : Hash(Symbol, DB::Any)
        @persisted_attributes || raise ArgumentError.new("#{self.class.name} was never loaded or saved: it has no values to restore")
      end

      private def restore_attributes_from(saved : Hash(Symbol, DB::Any), names : Enumerable(Symbol)?) : Nil
        restored = names ? saved.select(names.to_a) : saved
        cql_assign_stored(restored.transform_values { |value| value.is_a?(Bytes) ? value.dup : value })
      end

      private def check_attribute_name!(name : Symbol) : Nil
        current = attributes
        return if current.has_key?(name)
        raise ArgumentError.new("#{self.class.name} has no attribute :#{name}. Attributes: #{current.keys.join(", ")}")
      end

      # Takes the current values as the saved ones. Byte slices are copied, so changing one in
      # place still counts as a change.
      def clear_changes! : Nil
        @persisted_attributes = attributes.transform_values { |value| value.is_a?(Bytes) ? value.dup : value }
      end
    end
  end
end
