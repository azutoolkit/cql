module CQL
  # :nodoc:
  # Undo steps for in-memory state (such as a table declaration changed by `Schema#alter`) that the work inside one
  # transaction changed. Only the fiber that runs the transaction touches them.
  class RollbackHooks
    Log = CQL::ConfiguredLog

    @hooks = [] of ->

    def <<(hook : ->) : self
      @hooks << hook
      self
    end

    # The transaction rolled back: undoes the changes, newest first; a raising hook is logged, so the others still run.
    def run : Nil
      hooks, @hooks = @hooks, [] of ->
      hooks.reverse_each do |hook|
        hook.call
      rescue ex
        Log.warn &.emit("Rollback hook failed", error: ex.class.name, error_message: ex.message.to_s)
      end
    end

    # The transaction committed. An enclosing transaction can still roll the work back, so the hooks move to its
    # *parent* hooks; after the outermost commit there is no parent and they are dropped.
    def hand_to(parent : RollbackHooks?) : Nil
      return if parent.same?(self) # a frame of `Schema#transaction(tx)` shares its enclosing frame's hooks
      @hooks.each { |hook| parent << hook } if parent
      @hooks.clear
    end
  end
end
