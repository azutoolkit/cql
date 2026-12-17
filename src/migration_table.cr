module CQL
  # The table `Migrator#print_applied_migrations` and its siblings print: one row per migration, with a status mark.
  private struct MigrationTable
    private record Row, status : String, name : String, version : Int64

    @rows : Array(Row)

    def initialize(records : Array(MigrationRecord), status : String)
      @rows = records.map { |record| Row.new(status, record.name, record.version) }
    end

    # One row per migration, each with the mark of its own state.
    def initialize(statuses : Array(Migrator::Status))
      @rows = statuses.map do |status|
        name = status.shard.try { |shard| "#{status.name} (:#{shard})" } || status.name
        Row.new(mark(status.state), name, status.version)
      end
    end

    # Centers by what is seen: the colour codes around a mark take no column.
    private def center(text : String, width : Int32) : String
      room = width - text.gsub(/\e\[[0-9;]*m/, "").size
      return text if room <= 0
      "#{" " * (room // 2)}#{text}#{" " * (room - room // 2)}"
    end

    private def mark(state : Migrator::Status::State) : String
      case state
      in .applied? then "✔".colorize.green.to_s
      in .pending? then "⏱".colorize.yellow.to_s
      in .missing? then "?".colorize.red.to_s
      end
    end

    def print(io : IO = STDOUT) : Nil
      m = @rows
      return if m.empty?

      # Calculate dynamic column widths
      status_width = 6 # Reduced from 8 for better fit
      version_width = [7, m.max_of?(&.version.to_s.size) || 7].max
      name_width = [20, m.max_of?(&.name.size) || 20].max

      # Table header
      io.puts
      io.puts "┌#{"─" * (status_width + 2)}┬#{"─" * (name_width + 2)}┬#{"─" * (version_width + 2)}┐"
      io.puts "│ #{"Status".center(status_width)} │ #{"Migration".ljust(name_width)} │ #{"Version".rjust(version_width)} │"
      io.puts "├#{"─" * (status_width + 2)}┼#{"─" * (name_width + 2)}┼#{"─" * (version_width + 2)}┤"

      # Table rows
      m.each do |migration|
        formatted_name = migration.name.ljust(name_width)
        formatted_status = center(migration.status, status_width)

        # Right-align version numbers for better readability
        formatted_version = migration.version.to_s.rjust(version_width)

        io.puts "│ #{formatted_status} │ #{formatted_name} │ #{formatted_version} │"
      end

      # Table footer
      io.puts "└#{"─" * (status_width + 2)}┴#{"─" * (name_width + 2)}┴#{"─" * (version_width + 2)}┘"
      io.puts
    end
  end
end
