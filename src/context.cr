require "./compat"

module CQL
  # The database context of the running fiber: the role and shard its statements use (`CQL.connected_to`) and whether
  # writes are prevented (`CQL.while_preventing_writes`). Blocks nest; the innermost one that says something decides. A
  # fiber spawned inside a block starts with no context of its own, except one `CQL::Promise` starts: that one
  # carries its caller's.
  module Context
    # :nodoc:
    # One block's settings: a nil leaves that setting to the blocks around it.
    record Frame, role : Symbol?, prevent_writes : Bool?, shard : Symbol? = nil

    @@frames = {} of Fiber => Array(Frame)
    @@mutex = CQL::Compat::Mutex.new
    # How many fibers have a frame: while none has, reading the context takes no lock.
    @@fibers = Atomic(Int32).new(0)

    # :nodoc:
    # Runs the block with *frame* pushed; a nil frame pushes nothing (one `yield`, so a caller inlines the block once).
    def self.within(frame : Frame?, &)
      fiber = Fiber.current
      push(fiber, frame) if frame
      begin
        yield
      ensure
        pop(fiber) if frame
      end
    end

    private def self.push(fiber : Fiber, frame : Frame) : Nil
      @@mutex.synchronize do
        stack = @@frames[fiber]? || begin
          @@fibers.add(1)
          @@frames[fiber] = [] of Frame
        end
        stack << frame
      end
    end

    private def self.pop(fiber : Fiber) : Nil
      @@mutex.synchronize do
        stack = @@frames[fiber]
        stack.pop
        if stack.empty?
          @@frames.delete(fiber)
          @@fibers.sub(1)
        end
      end
    end

    # The role of the innermost block that names one, or nil.
    def self.role : Symbol?
      frames.try &.reverse_each.compact_map(&.role).first?
    end

    # The shard of the innermost block that names one, or nil.
    def self.shard : Symbol?
      frames.try &.reverse_each.compact_map(&.shard).first?
    end

    # Whether the innermost block that says so prevents writes.
    def self.preventing_writes? : Bool
      frames.try { |stack| prevented(stack) } || false
    end

    # :nodoc:
    # The running fiber's context as one frame (its role, shard and whether writes are prevented), or nil without one:
    # what a fiber spawned for it (`CQL::Promise`) runs `within`.
    def self.snapshot : Frame?
      stack = frames
      return if stack.nil? || stack.empty?
      Frame.new(stack.reverse_each.compact_map(&.role).first?, prevented(stack), stack.reverse_each.compact_map(&.shard).first?)
    end

    private def self.prevented(stack : Array(Frame)) : Bool
      stack.reverse_each { |frame| frame.prevent_writes.try { |prevent| return prevent } }
      false
    end

    private def self.frames : Array(Frame)?
      return if @@fibers.get.zero? # this fiber's own push is already visible, so 0 means it has none
      @@mutex.synchronize { @@frames[Fiber.current]?.try(&.dup) }
    end
  end

  # Runs the block with its statements on *role*'s connections (`CQL::RoutedSource`) and on *shard*
  # (`CQL::ShardedSource`), and returns its value; give one or both. With a role, writes are prevented in any role
  # other than `:writing` unless *prevent_writes* is false, and allowed in `:writing` unless it is true: the innermost
  # block that says so decides, so `connected_to(role: :writing)` lifts an outer `while_preventing_writes`. A block
  # with only a shard leaves the role and the write prevention to the blocks around it. A schema with one connection
  # source has no roles or shards: its statements run there, and only the write prevention applies. A binding
  # (`Model.on`, `Schema#bind`) is not routed.
  #
  # ```
  # CQL.connected_to(role: :reading) { User.count }
  # CQL.connected_to(shard: :eu) { Order.count }
  # ```
  def self.connected_to(role : Symbol? = nil, shard : Symbol? = nil, prevent_writes : Bool? = nil, &)
    raise ArgumentError.new("CQL.connected_to needs a role:, a shard: or both") if role.nil? && shard.nil?
    prevent = prevent_writes.nil? && role ? role != :writing : prevent_writes
    Context.within(Context::Frame.new(role, prevent, shard)) { yield }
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

  # The shard `connected_to` set for the running fiber, or nil.
  def self.current_shard : Symbol?
    Context.shard
  end

  # Whether the running fiber runs inside `connected_to` for *role* and *shard* (the innermost of each counts); a nil
  # argument is not checked.
  def self.connected_to?(role : Symbol? = nil, shard : Symbol? = nil) : Bool
    raise ArgumentError.new("CQL.connected_to? needs a role, a shard: or both") if role.nil? && shard.nil?
    (role.nil? || Context.role == role) && (shard.nil? || Context.shard == shard)
  end

  # Whether the running fiber's writes are refused.
  def self.preventing_writes? : Bool
    Context.preventing_writes?
  end
end
