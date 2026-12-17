require "./compat"

module CQL
  # The database context of the running fiber: the role its statements use (`CQL.connected_to`) and whether writes
  # are prevented (`CQL.while_preventing_writes`). Blocks nest; the innermost one that says something decides. A
  # fiber spawned inside a block starts with no context of its own, except one `CQL::Promise` starts: that one
  # carries its caller's.
  module Context
    # :nodoc:
    # One block's settings: *role* nil leaves the role to the blocks around it.
    record Frame, role : Symbol?, prevent_writes : Bool

    @@frames = {} of Fiber => Array(Frame)
    @@mutex = CQL::Compat::Mutex.new
    # How many fibers have a frame: while none has, reading the context takes no lock.
    @@fibers = Atomic(Int32).new(0)

    # :nodoc:
    def self.within(frame : Frame, &)
      fiber = Fiber.current
      @@mutex.synchronize do
        stack = @@frames[fiber]? || begin
          @@fibers.add(1)
          @@frames[fiber] = [] of Frame
        end
        stack << frame
      end
      begin
        yield
      ensure
        @@mutex.synchronize do
          stack = @@frames[fiber]
          stack.pop
          if stack.empty?
            @@frames.delete(fiber)
            @@fibers.sub(1)
          end
        end
      end
    end

    # The role of the innermost block that names one, or nil.
    def self.role : Symbol?
      frames.try &.reverse_each.compact_map(&.role).first?
    end

    # Whether the innermost block prevents writes.
    def self.preventing_writes? : Bool
      frames.try(&.last?.try(&.prevent_writes)) || false
    end

    # :nodoc:
    # The running fiber's context as one frame (its role and whether writes are prevented), or nil without one: what a
    # fiber spawned for it (`CQL::Promise`) runs `within`.
    def self.snapshot : Frame?
      stack = frames
      return if stack.nil? || stack.empty?
      Frame.new(stack.reverse_each.compact_map(&.role).first?, stack.last.prevent_writes)
    end

    private def self.frames : Array(Frame)?
      return if @@fibers.get.zero? # this fiber's own push is already visible, so 0 means it has none
      @@mutex.synchronize { @@frames[Fiber.current]?.try(&.dup) }
    end
  end

  # Runs the block with its statements on *role*'s connections (`CQL::RoutedSource`), and returns its value.
  # Writes are prevented in any role other than `:writing` unless *prevent_writes* is false, and allowed in
  # `:writing` unless it is true: the innermost block decides, so `connected_to(role: :writing)` lifts an outer
  # `while_preventing_writes`. A schema with one connection source has no roles: its statements run there, and only
  # the write prevention applies. A binding (`Model.on`, `Schema#bind`) is not routed.
  #
  # ```
  # CQL.connected_to(role: :reading) { User.count }
  # ```
  def self.connected_to(role : Symbol, prevent_writes : Bool? = nil, &)
    prevent = prevent_writes.nil? ? role != :writing : prevent_writes
    Context.within(Context::Frame.new(role, prevent)) { yield }
  end

  # Runs the block with every write refused (`CQL::ReadOnlyError`: an INSERT, UPDATE, DELETE, DDL or locking read), reads allowed,
  # and returns its value. `while_preventing_writes(false)` lifts it for a nested block.
  def self.while_preventing_writes(enabled : Bool = true, &)
    Context.within(Context::Frame.new(nil, enabled)) { yield }
  end

  # The role `connected_to` set for the running fiber, or nil.
  def self.current_role : Symbol?
    Context.role
  end

  # Whether the running fiber runs inside `connected_to(role)` for *role* (the innermost role counts).
  def self.connected_to?(role : Symbol) : Bool
    Context.role == role
  end

  # Whether the running fiber's writes are refused.
  def self.preventing_writes? : Bool
    Context.preventing_writes?
  end
end
