require "./database_tasks"

module CQL
  # The database tasks behind one entry point, for a command-line program:
  #
  # ```
  # exit CQL::Tasks.run(ARGV, DATABASE_URL, CQL::Adapter::Postgres) { AppDB }
  # ```
  #
  # `run` writes what it did to *io* (results and failures alike) and returns an exit code: 0 when the task
  # ran, 1 when it failed (and for `pending`, when a migration is not applied), 2 for an unknown task or an
  # argument the task does not take. It never raises and
  # never exits the process. The block builds the schema and is called at most once, only by the tasks that
  # need one, after `create`, `setup` and `reset` made sure the database is there; a refused argument
  # connects to nothing.
  class Tasks
    # Raised for an argument a task cannot take; `run` answers it with exit code 2.
    class UsageError < CQL::Error
    end

    # What a task takes after its name.
    enum Arguments
      None
      Force
      Steps
      Path

      def usage : String
        case self
        in None  then ""
        in Force then "[--force]"
        in Steps then "[n]"
        in Path  then "[path]"
        end
      end
    end

    # :nodoc:
    record Task, arguments : Arguments, summary : String, action : Proc(Tasks, Nil)

    DEFAULT_STRUCTURE_FILE = "db/structure.sql"

    private HELP  = {"help", "--help", "-h"}
    private TASKS = {
      "create"         => Task.new(:none, "Create the database", ->(tasks : Tasks) { tasks.create }),
      "drop"           => Task.new(:force, "Drop the database", ->(tasks : Tasks) { tasks.drop }),
      "setup"          => Task.new(:none, "Create, migrate and seed the database", ->(tasks : Tasks) { tasks.setup }),
      "reset"          => Task.new(:force, "Drop the database and set it up again", ->(tasks : Tasks) { tasks.reset }),
      "seed"           => Task.new(:none, "Run the seeds", ->(tasks : Tasks) { tasks.seed }),
      "migrate"        => Task.new(:none, "Apply the pending migrations", ->(tasks : Tasks) { tasks.migrate }),
      "rollback"       => Task.new(:steps, "Roll back the newest migration, or the n newest", ->(tasks : Tasks) { tasks.rollback }),
      "redo"           => Task.new(:none, "Roll back the newest migration and apply it again", ->(tasks : Tasks) { tasks.redo }),
      "status"         => Task.new(:none, "Show where every migration stands", ->(tasks : Tasks) { tasks.status }),
      "pending"        => Task.new(:none, "Fail (exit code 1) when a migration is not applied", ->(tasks : Tasks) { tasks.pending }),
      "structure:dump" => Task.new(:path, "Write the structure to a SQL file (#{DEFAULT_STRUCTURE_FILE}), replacing it", ->(tasks : Tasks) { tasks.structure_dump }),
      "structure:load" => Task.new(:path, "Run a structure file against the database", ->(tasks : Tasks) { tasks.structure_load }),
    }

    # The names of the tasks `run` knows, in the order `help` lists them.
    def self.names : Array(String)
      TASKS.keys
    end

    def self.run(args : Array(String), url : String, adapter : Adapter, io : IO = STDOUT, config : MigratorConfig = MigratorConfig.new, &schema : -> Schema) : Int32
      new(url, adapter, io, config, schema).run(args)
    end

    @built : Schema?
    # What `run` answers when the task did not raise.
    @code = 0
    @force = false
    @steps = 1
    @path = DEFAULT_STRUCTURE_FILE

    def initialize(@url : String, @adapter : Adapter, @io : IO, @config : MigratorConfig, @schema : -> Schema)
    end

    def run(args : Array(String)) : Int32
      attempt(args)
    rescue IO::Error # the io itself is gone: there is nowhere left to say so
      1
    end

    private def attempt(args : Array(String)) : Int32
      name = args.first?
      return usage(0) if name.nil? || HELP.includes?(name)
      task = TASKS[name]? || raise UsageError.new("Unknown task #{name.inspect}")
      accept(task.arguments, args[1..])
      task.action.call(self)
      @code
    rescue error : UsageError
      say error.message.to_s
      usage(2)
    rescue error
      say "#{args.first?} failed: #{reason(error)}"
      1
    end

    # Reads a task's arguments, before anything runs or connects.
    private def accept(kind : Arguments, args : Array(String)) : Nil
      return if args.empty?
      raise UsageError.new("Expected #{kind.usage.presence || "no argument"}, got #{args.join(" ").inspect}") if args.size > 1 || kind.none?
      argument = args.first
      case kind
      in .force? then @force = argument == "--force" || raise UsageError.new("Expected --force or nothing, got #{argument.inspect}")
      in .steps? then @steps = steps(argument)
      in .path?  then @path = path(argument)
      in .none?  then nil
      end
    end

    private def steps(argument : String) : Int32
      steps = argument.to_i? if argument.each_char.all?(&.ascii_number?)
      return steps if steps && steps > 0
      raise UsageError.new("Expected a number of migrations from 1 to #{Int32::MAX}, got #{argument.inspect}")
    end

    private def path(argument : String) : String
      return argument unless argument.empty? || argument.starts_with?('-')
      raise UsageError.new("Expected a file path, got #{argument.inspect}")
    end

    # The error's message and those of what caused it: a refused connection says why only in its cause.
    private def reason(error : Exception) : String
      messages = [] of String
      current = error
      while current
        messages << (current.message.presence || current.class.name)
        current = current.cause
      end
      messages.uniq.join(": ")
    end

    protected def create : Nil
      say Database.create(@url, @adapter) ? "Created the database" : "The database is already there"
    end

    protected def drop : Nil
      say Database.drop(@url, @adapter, @force) ? "Dropped the database" : "There was no database to drop"
    end

    protected def setup : Nil
      Database.setup(@url, @adapter, @config) { schema }
      say "The database is set up"
    end

    protected def reset : Nil
      Database.reset(@url, @adapter, @config, @force) { schema }
      say "The database is reset"
    end

    protected def seed : Nil
      schema.database.seed
      say "Seeded the database"
    end

    protected def migrate : Nil
      schema.database.migrate(@config)
      say "The database is migrated"
    end

    protected def rollback : Nil
      migrator.rollback(@steps)
      say "Rolled back"
    end

    protected def redo : Nil
      migrator.redo
      say "Redone"
    end

    protected def status : Nil
      migrator.print_status(@io)
    end

    protected def pending : Nil
      migrator.check_pending!
      say "No migration is pending"
    rescue error : PendingMigrationError
      say error.summary
      @code = 1
    end

    protected def structure_dump : Nil
      schema.database.structure_dump(@path, @config)
      say "Wrote the structure to #{@path}"
    end

    protected def structure_load : Nil
      schema.database.structure_load(@path)
      say "Loaded the structure from #{@path}"
    end

    # The block's schema, built once for the run.
    private def schema : Schema
      @built ||= @schema.call
    end

    private def migrator : Migrator
      schema.migrator(@config)
    end

    private def say(message : String) : Nil
      @io.puts message
    end

    private def usage(code : Int32) : Int32
      lines = TASKS.map { |name, task| {"#{name} #{task.arguments.usage}".strip, task.summary} }
      lines << {"help", "List the tasks"}
      width = lines.max_of(&.first.size)
      say "Tasks:"
      lines.each { |name, summary| say "  #{name.ljust(width)}  #{summary}" }
      code
    end
  end
end
