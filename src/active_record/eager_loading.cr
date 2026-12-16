module CQL::ActiveRecord
  # Eager loading: `Author.eager_load(:posts)` reads the authors and their posts in one query, each association
  # through a `LEFT OUTER JOIN`, and builds each model from its own columns of every row.
  #
  # A row holds the owner's columns, then for each association a marker (the target's join column, NULL when the
  # owner has no match) followed by the target table's columns. `SlicedResultSet` shows one model only its columns,
  # under the names it reads, so each model is built as any read builds it. Every `belongs_to`, `has_one` and
  # `has_many` that can be preloaded generates `_eager_step_<name>`; `cql_eager_step` finds it by name.
  module EagerLoading
    # :nodoc:
    # A column of an eager-loaded row, or a column under another name (a class marker, see `SingleTableInheritance`).
    alias Selected = CQL::BaseColumn | {CQL::BaseColumn, Symbol}

    macro included
      {% verbatim do %}
        # :nodoc:
        # The step that reads and attaches association *name*, or an `ArgumentError` saying why there is none.
        def self.cql_eager_step(name : Symbol) : CQL::ActiveRecord::EagerLoading::Step(self)
          {% begin %}
            case name
            {% for method in @type.class.methods %}
              {% if method.name.starts_with?("_eager_step_") %}
                when {{ method.name.stringify.gsub(/^_eager_step_/, "").id.symbolize }}
                  return {{ method.name.id }}
              {% end %}
            {% end %}
            end
          {% end %}
          unless cql_association_names.includes?(name)
            raise ArgumentError.new("#{self} has no association #{name.inspect}")
          end
          raise ArgumentError.new("#{self}'s #{name.inspect} cannot be eager loaded: only belongs_to, has_one and " \
                                  "has_many associations that cache their records are joined; use preload(#{name.inspect})")
        end
      {% end %}
    end

    # :nodoc:
    # Reads one association's columns from each row and attaches what it read to the owners.
    abstract class Step(Owner)
      getter name : Symbol
      # Whether an owner can join several rows (a has_many, or a has_one with duplicates), so that a row limit
      # would count joined rows, not owners.
      getter? collection : Bool

      def initialize(@name : Symbol, @collection : Bool)
      end

      # Reads the marker and *names* columns of the current row of *rows* (the marker at *offset*) for *owner*.
      abstract def read(rows : DB::ResultSet, offset : Int32, names : Array(String), owner : String,
                        binding : CQL::Binding?, strict : Bool) : Nil

      # *owner* with what was read for *key* attached.
      abstract def attach(owner : Owner, key : String) : Owner

      # The conditions of the target model's own query (its `default_scope`, the soft-delete filter), which the
      # join adds so that the records read are those `preload` would read.
      abstract def target_condition : Expression::Condition?

      # The target model's `inheritance_column`: its rows start with the class marker, which builds each as its class.
      abstract def inheritance_column : Symbol?
    end

    # :nodoc:
    class Collect(Owner, Target) < Step(Owner)
      # Targets by primary key, so owners that share one share the record, as preloading does.
      @shared = {} of String => Target
      @found = {} of String => Array(Target)
      @keys = {} of String => Set(String)

      def initialize(name : Symbol, collection : Bool, @assign : Proc(Owner, Array(Target), Owner))
        super(name, collection)
      end

      def read(rows : DB::ResultSet, offset : Int32, names : Array(String), owner : String,
               binding : CQL::Binding?, strict : Bool) : Nil
        list = @found[owner] ||= [] of Target
        if rows.read.nil?
          names.size.times { rows.read }
          return
        end
        target = Target.new(SlicedResultSet.new(rows, offset + 1, names))
        key = target.id.to_s
        return unless (@keys[owner] ||= Set(String).new).add?(key)
        list << (@shared[key] ||= bound(target, binding, strict))
      end

      def attach(owner : Owner, key : String) : Owner
        @assign.call(owner, @found[key]? || [] of Target)
      end

      def inheritance_column : Symbol?
        Target.inheritance_column
      end

      def target_condition : Expression::Condition?
        Target.query.query.where.try(&.condition)
      end

      private def bound(target : Target, binding : CQL::Binding?, strict : Bool) : Target
        target = target.with_binding(binding)
        strict ? target.strict_loading! : target
      end
    end

    # :nodoc:
    # The columns of *rows* from *offset* on, under *names*: what one model of a joined row reads. Reads go to
    # *rows*, so its driver's conversions (times on SQLite, numerics on PostgreSQL) apply.
    class SlicedResultSet < DB::ResultSet
      def initialize(@rows : DB::ResultSet, @offset : Int32, @names : Array(String))
        super(@rows.statement)
      end

      def move_next : Bool
        raise NotImplementedError.new("a sliced row is read in place")
      end

      def column_count : Int32
        @names.size
      end

      def column_name(index : Int32) : String
        @names[index]
      end

      def read
        @rows.read
      end

      def read(type : T.class) forall T
        @rows.read(type)
      end

      def next_column_index : Int32
        @rows.next_column_index - @offset
      end

      protected def do_close
      end
    end
  end
end
