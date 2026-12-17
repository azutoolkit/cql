module CQL::ActiveRecord
  # Strict loading: a record that is strict refuses to read an association it was not given, so an N+1 query shows
  # up where it happens instead of in a slow page. A record is strict when it was read through a `strict_loading`
  # relation (`Post.strict_loading.all`), when its model says `strict_loading_by_default`, or after
  # `strict_loading!`; records preloaded for a strict record are strict too. Reading an association that was not
  # preloaded then calls `StrictLoading.violation`, which raises `CQL::StrictLoadingViolationError` or, with
  # `CQL.config.strict_loading_violation = :log`, logs a warning and reads it.
  module StrictLoading
    @[DB::Field(ignore: true)]
    @[JSON::Field(ignore: true)]
    @[YAML::Field(ignore: true)]
    @cql_strict_loading : Bool? = nil

    macro included
      # Whether records of this model are strict until told otherwise (see `strict_loading_by_default`).
      def self.strict_loading_by_default? : Bool
        false
      end
    end

    # Makes every record of the model strict unless `strict_loading!(false)` lifts it on one (subclasses too).
    macro strict_loading_by_default(value = true)
      def self.strict_loading_by_default? : Bool
        {{ value }}
      end
    end

    # Whether reading an association that was not preloaded is refused (see `StrictLoading`).
    def strict_loading? : Bool
      strict = @cql_strict_loading
      strict.nil? ? self.class.strict_loading_by_default? : strict
    end

    # Marks the record strict (`false` lifts it, also on a model that is strict by default) and returns it.
    def strict_loading!(value : Bool = true) : self
      @cql_strict_loading = value
      self
    end

    # Runs the block with this record not strict (its `dependent:` strategies read what they delete), then puts its
    # strictness back.
    private def without_strict_loading(&)
      saved = @cql_strict_loading
      @cql_strict_loading = false
      begin
        yield
      ensure
        @cql_strict_loading = saved
      end
    end

    # :nodoc:
    # Called before *owner*'s association *association* reads its records lazily.
    def self.check(owner, association : String) : Nil
      violation(owner.class.name, association) if owner.strict_loading?
    end

    # :nodoc:
    def self.violation(model : String, association : String) : Nil
      error = CQL::StrictLoadingViolationError.new(model, association)
      raise error if CQL.config.strict_loading_violation.raise?
      ::Log.for("cql.strict_loading").warn { error.message }
    end
  end
end
