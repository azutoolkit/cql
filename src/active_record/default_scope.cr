module CQL
  module ActiveRecord
    # Lets CQL read a record by its key past the model's `default_scope`: `create!` reading back the row it
    # wrote, `reload!`, uniqueness checks and dependent deletes see every row, as `Model.unscoped` would, but
    # keep the soft-delete filter and any `self.query` of the model's own. Kept per fiber, for every model: a
    # callback that queries another model inside such a read sees that model unscoped too.
    module DefaultScope
      @@skipping = Set(UInt64).new
      @@mutex = CQL::Compat::Mutex.new
      # How many fibers skip now: with none, `skipped?` answers without the lock.
      @@active = Atomic(Int32).new(0)

      def self.skip(&)
        fiber = Fiber.current.object_id
        added = @@mutex.synchronize { @@skipping.add?(fiber) }
        @@active.add(1) if added
        begin
          yield
        ensure
          if added
            @@mutex.synchronize { @@skipping.delete(fiber) }
            @@active.sub(1)
          end
        end
      end

      def self.skipped? : Bool
        return false if @@active.get.zero?
        @@mutex.synchronize { @@skipping.includes?(Fiber.current.object_id) }
      end
    end
  end
end
