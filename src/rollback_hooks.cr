module CQL
  # :nodoc:
  # What the work inside one transaction left to do once it ends: undo steps for in-memory state (such as a table
  # declaration changed by `Schema#alter`), run first when it rolls back; callbacks for a rollback (`after_rollback`),
  # run after them; and callbacks for the outermost commit (`after_commit`). Only the fiber that runs the transaction
  # touches them.
  class RollbackHooks
    Log = CQL::ConfiguredLog

    @hooks = [] of ->
    @rollback_callbacks = [] of ->
    @commit_callbacks = [] of ->

    def <<(hook : ->) : self
      @hooks << hook
      self
    end

    def on_rollback_callback(hook : ->) : Nil
      @rollback_callbacks << hook
    end

    def on_commit(hook : ->) : Nil
      @commit_callbacks << hook
    end

    # The transaction rolled back: undoes the changes, newest first, then runs the rollback callbacks in the order
    # they were added; the commit callbacks are dropped. A raising hook is logged, so the others still run.
    def run : Nil
      hooks, @hooks = @hooks, [] of ->
      callbacks, @rollback_callbacks = @rollback_callbacks, [] of ->
      @commit_callbacks.clear
      hooks.reverse_each { |hook| RollbackHooks.call_logged("Rollback hook", hook) }
      callbacks.each { |callback| RollbackHooks.call_logged("after_rollback callback", callback) }
    end

    # The outermost transaction committed: runs the commit callbacks in the order they were added and drops the rest.
    def committed : Nil
      callbacks, @commit_callbacks = @commit_callbacks, [] of ->
      @hooks.clear
      @rollback_callbacks.clear
      callbacks.each { |callback| RollbackHooks.call_logged("after_commit callback", callback) }
    end

    # The transaction committed. An enclosing transaction can still roll the work back, so everything moves to its
    # *parent* hooks; with no parent (the outermost commit was not seen as such) it is dropped.
    def hand_to(parent : RollbackHooks?) : Nil
      return if parent.same?(self) # a frame of `Schema#transaction(tx)` shares its enclosing frame's hooks
      if parent
        @hooks.each { |hook| parent << hook }
        @rollback_callbacks.each { |callback| parent.on_rollback_callback(callback) }
        @commit_callbacks.each { |callback| parent.on_commit(callback) }
      end
      @hooks.clear
      @rollback_callbacks.clear
      @commit_callbacks.clear
    end

    # Calls *hook*, logging what it raises instead of raising: the transaction's outcome is already decided.
    def self.call_logged(what : String, hook : ->) : Nil
      hook.call
    rescue ex
      Log.warn &.emit("#{what} failed", error: ex.class.name, error_message: ex.message.to_s)
    end
  end
end
