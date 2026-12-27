module CQL
  module ActiveRecord
    # Generates, for every model, the pieces of the typed query DSL
    # (`where { age >= 18 }`, `joins(:profile) { ... }`):
    #
    # - `Model::Columns`: one typed accessor per column getter, and one per
    #   association that returns the target model's `Columns`;
    # - `Model.cql_columns` and `Model.cql_association(name)`;
    # - `Model::Association`, an enum of the model's associations, so that a literal name in `joins`, `preload` and
    #   `where.missing` is checked when the program compiles, and `Model.cql_association_name` back to the name;
    # - `Model::Row`: a lightweight record for partial selects, where every
    #   column is nilable.
    #
    # Columns are discovered from typed getters, so an accessor exists exactly
    # when the model declares a scalar getter of that name.
    module TypedColumns
      # Plus any enum type: a column of one is a `Col` of the enum.
      SCALAR_TYPES     = %w[String Int8 Int16 Int32 Int64 UInt8 UInt16 UInt32 UInt64 Float32 Float64 Bool Time UUID JSON::Any BigDecimal]
      INTERNAL_GETTERS = %w[destroyed run_destroy_callbacks run_after_destroy_callbacks]

      macro included
        {% verbatim do %}
          macro finished
            {% owner = @type %}
            {% pk = @type.constant(:CQL_PRIMARY_KEY_TYPE).stringify %}
            {% owner_key = @type.constant(:CQL_PRIMARY_KEY_COLUMN) || :id %}
            # The column the `id` getter reads: the key, or on a composite key the column of that name
            {% composite = @type.constant(:CQL_PRIMARY_KEY_COLUMNS) %}
            {% id_column = composite ? :id : owner_key %}

            {% associations = [] of Nil %}
            {% for const in CQL::ActiveRecord::AssociationRegistry.constants %}
              {% meta = CQL::ActiveRecord::AssociationRegistry.constant(const).resolve %}
              {% associations << meta if meta.constant(:OWNER).resolve == owner %}
            {% end %}

            {% columns = [] of Nil %}
            {% for method in owner.methods %}
              {% if method.args.empty? && method.return_type && method.body.stringify == "@" + method.name.stringify && !method.name.ends_with?("=") && !method.name.ends_with?("?") && !method.name.ends_with?("!") %}
                {% parts = method.return_type.stringify.gsub(/[()]/, "").split("|").map(&.strip).reject { |part| part == "::Nil" || part == "Nil" } %}
                {% if parts.size == 1 %}
                  {% type = parts[0] == "Pk" ? pk : parts[0] %}
                  {% node = !CQL::ActiveRecord::TypedColumns::SCALAR_TYPES.includes?(type) && type =~ /\A(::)?[A-Z]\w*(::[A-Z]\w*)*\z/ ? parse_type(type) : nil %}
                  {% resolved = node.is_a?(Path) ? node.resolve? : nil %}
                  {% if (CQL::ActiveRecord::TypedColumns::SCALAR_TYPES.includes?(type) || (resolved && resolved < ::Enum)) && !CQL::ActiveRecord::TypedColumns::INTERNAL_GETTERS.includes?(method.name.stringify) %}
                    {% return_type = method.return_type.stringify %}
                    {% nilable = return_type.includes?("Nil") && (method.name.stringify != "id" || composite) && method.name.stringify != owner_key.id.stringify %}
                    {% columns << {method.name.stringify, type, nilable} %}
                  {% end %}
                {% end %}
              {% end %}
            {% end %}

            {% if pk == "UUID" && !columns.any? { |column| column[0] == "id" } %}
              {% columns << {"id", "UUID", false} %}
            {% end %}

            struct Columns
              def initialize(@table_alias : String)
              end

              {% for column in columns %}
                {% type = column[1] %}
                {% prefix = column[2] ? "CQL::DSL::Nullable" : "CQL::DSL::" %}
                {% klass = type == "String" ? prefix + "TextCol" : (type == "JSON::Any" ? prefix + "JsonCol" : prefix + "Col(" + type + ")") %}
                def {{ column[0].id }} : {{ klass.id }}
                  {{ klass.id }}.new(::Expression::Column.new({{ owner }}.cql_column(:{{ column[0].id }}), alias_name: @table_alias))
                end
              {% end %}

              {% if owner_key != :id && !columns.any? { |column| column[0] == owner_key.id.stringify } %}
                def {{ owner_key.id }}
                  id
                end
              {% end %}

              {% for meta in associations.reject { |meta| meta.constant(:KIND) == :polymorphic } %}
                {% target = meta.constant(:TARGET) %}
                def {{ meta.constant(:ASSOCIATION).id }} : {{ target }}::Columns
                  {{ target }}.cql_columns
                end
              {% end %}
            end

            # A row of a partial select: only the selected columns are filled in.
            struct Row
              include DB::Serializable
              include DB::Serializable::NonStrict

              {% for column in columns %}
                {% name = column[0] %}
                {% type = column[1] %}
                {% stored = (type == "UUID" || type == "JSON::Any") ? "String" : type %}
                @[DB::Field(key: {{ name == "id" ? id_column.id.stringify : name }}{% if type == "UUID" %}, converter: CQL::UUIDStorageConverter{% end %})]
                @{{ name.id }} : {{ stored.id }}? = nil

                {% if type == "UUID" %}
                  def {{ name.id }} : UUID?
                    @{{ name.id }}.try { |text| UUID.new(text) }
                  end
                {% elsif type == "JSON::Any" %}
                  def {{ name.id }} : JSON::Any?
                    @{{ name.id }}.try { |text| JSON.parse(text) }
                  end
                {% else %}
                  def {{ name.id }} : {{ type.id }}?
                    @{{ name.id }}
                  end
                {% end %}
              {% end %}

              {% if owner_key != :id && !columns.any? { |column| column[0] == owner_key.id.stringify } %}
                def {{ owner_key.id }}
                  id
                end
              {% end %}
            end

            # The typed column proxy for this model's table.
            def self.cql_columns : Columns
              Columns.new(table.to_s)
            end

            # The schema column, or a clear error when the getter has no column behind it.
            # The `id` getter maps to the declared primary key column; on a composite key, to the column named `id`.
            def self.cql_column(name : Symbol) : CQL::BaseColumn
              if name == :id && composite_primary_key? && !table_columns.has_key?(:id)
                raise ArgumentError.new("#{self} has a composite primary key (#{primary_key_columns.join(", ")}): name its columns instead of id")
              end
              table_columns[name == :id ? {{ id_column }} : name]? || raise ArgumentError.new("#{self} has no column #{name.inspect} in table #{table}. Columns: #{table_columns.keys.join(", ")}")
            end

            # The names of this model's columns, for error messages.
            def self.cql_column_names : Array(Symbol)
              [{% for column in columns %}:{{ column[0].id }}, {% end %}{% if owner_key != :id && !columns.any? { |column| column[0] == owner_key.id.stringify } %}:{{ owner_key.id }}, {% end %}] of Symbol
            end

            {% names = associations.map(&.constant(:ASSOCIATION).id.stringify) %}
            {% if owner.has_constant?(:DEPENDENT_ASSOCIATIONS) %}
              {% names = (names + owner.constant(:DEPENDENT_ASSOCIATIONS).map(&.id.stringify)).uniq %}
            {% end %}

            # The names of every association the model declares, many_to_many included.
            def self.cql_association_names : Array(Symbol)
              [{% for name in names %}:{{ name.id }}, {% end %}] of Symbol
            end

            # The model's associations, so that a literal name is checked when the program compiles:
            # `joins(:comments)` takes `:comments` as `Association::Comments`, and `joins(:commentz)` does not compile.
            # A model without associations has only a placeholder member, which no query accepts.
            enum Association
              {% for name in names %}
                {{ name.camelcase.id }}
              {% end %}
              {% if names.empty? %}
                CqlNone
              {% end %}
            end

            # The association a member of `Association` stands for.
            def self.cql_association_name(member : Association) : Symbol
              case member
              {% for name in names %}
                when Association::{{ name.camelcase.id }} then :{{ name.id }}
              {% end %}
              else
                raise ArgumentError.new("#{self} has no associations")
              end
            end

            # The association named by *name*, given at run time (`joins("comments")`): raises when the model has none
            # of that name.
            def self.cql_association_name(name : String) : Symbol
              case name
              {% for name in names %}
                when {{ name }} then :{{ name.id }}
              {% end %}
              else
                raise ArgumentError.new("#{self} has no association :#{name}. Associations: #{cql_association_names.empty? ? "none" : cql_association_names.join(", ")}")
              end
            end

            # The joined table, its column in the ON condition and that condition, for an association: used by
            # `joins`, and by `where.missing` (that column is NULL when no row joins).
            def self.cql_association(name : Symbol) : {Symbol, Symbol, Proc(::Expression::FilterBuilder, ::Expression::ConditionBuilder)}
              case name
              {% for meta in associations.select { |meta| meta.constant(:KIND) == :through } %}
                when :{{ meta.constant(:ASSOCIATION).id }}
                  raise ArgumentError.new("#{self}'s #{{{ meta.constant(:ASSOCIATION) }}.inspect} goes through " \
                                          "#{{{ meta.constant(:THROUGH) }}.inspect}: a join block and where.missing do not follow it; " \
                                          "use joins(#{{{ meta.constant(:ASSOCIATION) }}.inspect}) or name both steps")
              {% end %}
              {% for meta in associations.select { |meta| meta.constant(:KIND) == :polymorphic } %}
                when :{{ meta.constant(:ASSOCIATION).id }}
                  raise ArgumentError.new("#{self}'s #{{{ meta.constant(:ASSOCIATION) }}.inspect} is polymorphic: its rows are in " \
                                          "#{{{ meta.constant(:TARGETS).map(&.stringify).join(" or ") }}}'s table, so joins and " \
                                          "where.missing cannot follow it; query each model by its id and type columns")
              {% end %}
              {% for meta in associations.reject { |meta| meta.constant(:KIND) == :through || meta.constant(:KIND) == :polymorphic } %}
                {% target = meta.constant(:TARGET) %}
                {% fk = meta.constant(:FOREIGN_KEY) %}
                {% target_key = meta.constant(:TARGET).resolve.constant(:CQL_PRIMARY_KEY_COLUMN) || :id %}
                {% target_column, owner_column = meta.constant(:KIND) == :belongs_to ? {target_key, fk} : {fk, owner_key} %}
                {% foreign_type = meta.has_constant?(:FOREIGN_TYPE) ? meta.constant(:FOREIGN_TYPE) : nil %}
                when :{{ meta.constant(:ASSOCIATION).id }}
                  {% if foreign_type %}
                    { {{ target }}.table, :{{ target_column.id }}, ->(j : ::Expression::FilterBuilder) { j.table({{ target }}.table).{{ target_column.id }}.eq(j.table({{ owner }}.table).{{ owner_column.id }}) & j.table({{ target }}.table).{{ foreign_type.id }}.eq({{ owner }}.polymorphic_name) } }
                  {% else %}
                    { {{ target }}.table, :{{ target_column.id }}, ->(j : ::Expression::FilterBuilder) { j.table({{ target }}.table).{{ target_column.id }}.eq(j.table({{ owner }}.table).{{ owner_column.id }}) } }
                  {% end %}
              {% end %}
              else
                if cql_association_names.includes?(name)
                  raise ArgumentError.new("#{self}'s #{name.inspect} is a many_to_many association: joins and where.missing " \
                                          "do not follow one; join its join table by hand")
                end
                raise ArgumentError.new("#{self} has no association #{name.inspect}. Associations: #{([{% for meta in associations %}{{ meta.constant(:ASSOCIATION).id.stringify }}, {% end %}] of String).join(", ")}")
              end
            end

            # The association name of each step `cql_association_path(path)` joins, a through association giving its
            # two (`[:taggings, :tag]`): two steps are the same join when the names up to them are the same.
            def self.cql_association_name_path(path : Array(Symbol)) : Array(Symbol)
              case path.first
              {% for meta in associations.select { |meta| meta.constant(:KIND) == :through } %}
                when :{{ meta.constant(:ASSOCIATION).id }}
                  return cql_through_{{ meta.constant(:ASSOCIATION).id }}_names(path[1..])
              {% end %}
              end
              return [path.first] if path.size == 1
              cql_association(path.first) if cql_association_names.includes?(path.first) # names a polymorphic or many_to_many association
              case path.first
              {% for meta in associations.reject { |meta| meta.constant(:KIND) == :through || meta.constant(:KIND) == :polymorphic } %}
                when :{{ meta.constant(:ASSOCIATION).id }}
                  [path.first] + {{ meta.constant(:TARGET) }}.cql_association_name_path(path[1..])
              {% end %}
              else
                raise ArgumentError.new("#{self} has no association #{path.first.inspect}")
              end
            end

            # `cql_association` for each step of *path*, each step an association of the previous step's model:
            # `[:posts, :comments]` is this model's posts, then the posts' comments.
            def self.cql_association_path(path : Array(Symbol)) : Array({Symbol, Symbol, Proc(::Expression::FilterBuilder, ::Expression::ConditionBuilder)})
              case path.first
              {% for meta in associations.select { |meta| meta.constant(:KIND) == :through } %}
                when :{{ meta.constant(:ASSOCIATION).id }}
                  return cql_through_{{ meta.constant(:ASSOCIATION).id }}_steps(path[1..])
              {% end %}
              end
              steps = [cql_association(path.first)] of {Symbol, Symbol, Proc(::Expression::FilterBuilder, ::Expression::ConditionBuilder)}
              return steps if path.size == 1
              case path.first
              {% for meta in associations.reject { |meta| meta.constant(:KIND) == :through || meta.constant(:KIND) == :polymorphic } %}
                when :{{ meta.constant(:ASSOCIATION).id }}
                  steps + {{ meta.constant(:TARGET) }}.cql_association_path(path[1..])
              {% end %}
              else
                raise ArgumentError.new("#{self} has no association #{path.first.inspect}")
              end
            end
          end
        {% end %}
      end
    end
  end
end
