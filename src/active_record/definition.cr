module CQL
  module ActiveRecord
    module Definition
      macro included
        @@schema : CQL::Schema? = nil
        @@table : Symbol? = nil

        # Define the schema and/or table for the model. With the `db_context` macro the one
        # left out is inferred; a runtime call leaves it at its current value.
        # - **@param** schema [CQL::Schema?] The schema to use
        # - **@param** table [Symbol?] The table to use
        # - **@return** [Nil]
        #
        # **Example** Defining the schema and table
        #
        # ```
        # class User
        #   include CQL::ActiveRecord::Model(Int64)
        #   db_context AcmeDB, :users
        # end
        # ```
        #
        # **Example** Defining only one of them
        #
        # ```
        # class Author
        #   include CQL::ActiveRecord::Model(Int64)
        #   db_context table: :users # schema: AcmeDB, the one schema declaring `:users`
        # end
        #
        # class Comment
        #   include CQL::ActiveRecord::Model(Int64)
        #   db_context schema: AcmeDB # table: `:comments`, from the type name
        # end
        # ```
        def self.db_context(schema : CQL::Schema? = nil, table : Symbol? = nil)
          @@schema = schema if schema
          @@table = table if table
        end

        def self.primary_key_column : Symbol
          :id
        end

        # The primary key's columns, in key order: one for a single-column key.
        def self.primary_key_columns : Array(Symbol)
          [primary_key_column]
        end

        # The key's column and *key*, bound: the WHERE of the row *key* names (one pair per column for a composite key).
        def self.primary_key_conditions(key) : Hash(Symbol, DB::Any)
          {primary_key_column => CQL::ActiveRecord::IdChunks.bound(key)} of Symbol => DB::Any
        end

        # Whether the primary key is several columns (`db_context ..., primary_key: [...]`).
        def self.composite_primary_key? : Bool
          {% if Pk < Tuple %} true {% else %} false {% end %}
        end

        # The primary key column as an expression, for conditions a where-hash cannot express (`IN`).
        protected def self.primary_key_expression : ::Expression::Column
          ::Expression::Column.new(cql_column(primary_key_column))
        end

        {% verbatim do %}
          macro db_context(schema = nil, table = nil, primary_key = :id)
            {% composite = primary_key.is_a?(ArrayLiteral) %}
            {% key_type = ([@type] + @type.ancestors.reject(&.module?)).map(&.constant(:CQL_PRIMARY_KEY_TYPE)).find { |kind| kind }.resolve %}
            {% if composite %}
              {% raise "db_context for #{@type}: a composite primary_key needs at least two columns, got #{primary_key}" unless primary_key.size >= 2 && primary_key.all?(&.is_a?(SymbolLiteral)) %}
              {% raise "db_context for #{@type}: primary_key #{primary_key} needs Model({#{primary_key.map { "T" }.join(", ").id}}) with one type per column, got Model(#{key_type})" unless key_type < Tuple && key_type.type_vars.size == primary_key.size %}
            {% else %}
              {% raise "db_context for #{@type}: primary_key must be a Symbol or an array of Symbols, got #{primary_key}" unless primary_key.is_a?(SymbolLiteral) %}
              {% raise "db_context for #{@type}: Model(#{key_type}) is a composite key: give primary_key: [...] with one column per type" if key_type < Tuple %}
            {% end %}
            {% if schema %}
              CQL_SCHEMA_CONTEXT = {{schema}}
            {% end %}
            {% if table %}
              CQL_TABLE_NAME = {{table}}
            {% end %}
            CQL_PRIMARY_KEY_COLUMN = {{composite ? primary_key.first : primary_key}}
            {% if composite %}
              CQL_PRIMARY_KEY_COLUMNS = {{primary_key}}
            {% end %}

            self.db_context(schema: {{schema}}, table: {{table}})

            {% if composite %}
              def self.primary_key_column : Symbol
                raise ArgumentError.new("#{name} has a composite primary key: use primary_key_columns")
              end

              def self.primary_key_columns : Array(Symbol)
                {{primary_key}}
              end

              # The key's columns and *key*'s values, bound: the WHERE of the row *key* names.
              def self.primary_key_conditions(key : {{key_type}}) : Hash(Symbol, DB::Any)
                {
                  {% for column, index in primary_key %}
                    {{column}} => CQL::ActiveRecord::IdChunks.bound(key[{{index}}]),
                  {% end %}
                } of Symbol => DB::Any
              end

              # The values of the key's properties, as a tuple, whether or not the record has a row yet.
              def primary_key_value : {{key_type}}
                { {% for column in primary_key %} {{column.id}}, {% end %} }
              end

              # Sets the key's properties from *key*.
              def primary_key_value=(key : {{key_type}})
                {% for column, index in primary_key %}
                  self.{{column.id}} = key[{{index}}]
                {% end %}
              end

              def self.new(rs : ::DB::ResultSet)
                record = previous_def
                record._cql_loaded!
                record
              end
            {% elsif primary_key != :id %}
              def self.primary_key_column : Symbol
                {{primary_key}}
              end

              # Re-declares Identifyable's id storage so DB::Serializable maps it to the declared column
              {% if CQL_PRIMARY_KEY_TYPE.resolve == UUID %}
                @[DB::Field(key: {{primary_key.id.stringify}}, converter: CQL::UUIDStorageConverter)]
                @_id_storage : String? = nil
              {% else %}
                @[DB::Field(key: {{primary_key.id.stringify}})]
                @id : {{CQL_PRIMARY_KEY_TYPE}}? = nil
              {% end %}

              def {{primary_key.id}} : {{CQL_PRIMARY_KEY_TYPE}}?
                id
              end

              def {{primary_key.id}}! : {{CQL_PRIMARY_KEY_TYPE}}
                id!
              end

              def {{primary_key.id}}? : {{CQL_PRIMARY_KEY_TYPE}}?
                id?
              end

              def {{primary_key.id}}=(id : {{CQL_PRIMARY_KEY_TYPE}})
                self.id = id
              end
            {% end %}
          end
        {% end %}

        def self.table_columns
          schema.fetch_table(table, model: name).columns
        end

        def self.table_column(column : Symbol)
          schema.fetch_table(table, model: name).fetch_column(column).expression
        end

        # Return the adapter for the schema
        # - **@return** [CQL::Adapter] The adapter
        # **Example** Fetching the adapter
        # ```
        # User.adapter
        # ```
        def self.adapter
          schema.adapter
        end

        # Build a new object of type T with the given attributes
        # - **@param** fields [NamedTuple] The attributes to use, as named arguments
        # - **@return** [T] The new object
        #
        # **Example** Building a new user object
        #
        # ```
        # User.build(name: "Alice", email: "alice@example.com")
        # ```
        #
        def self.build(**fields)
          new(**fields)
        end

        # :nodoc:
        # The values of *fields* as an insert or update binds them: normalized (`normalizes`), enum members as their
        # column stores them.
        def self.cql_bindings(fields) : Hash(Symbol, DB::Any)
          CQL::EnumStorage.bindings(cql_normalized(fields), schema.tables[table]?)
        end

        # As `build`, then yields the record so the block can set what the initializer does not take. A class
        # model only: a struct's block would get a copy.
        def self.build(**fields, & : self ->)
          CQL::ActiveRecord::BlockRecord.check!(self)
          record = new(**fields)
          yield record
          record
        end

        # Builds a new, unsaved object from a hash of column values. The primary key is ignored, so a
        # hash from request params cannot make `save` update an existing row; pass
        # `with_primary_key: true` only for trusted data (a record that is then saved updates that row).
        # - **@param** hash_attrs [Hash(Symbol, DB::Any)] The attributes to use
        # - **@return** [T] The new object
        #
        # **Example** Building a new user object
        #
        # ```
        # User.from_hash({:name => "Alice", :email => "alice@example.com"} of Symbol => DB::Any)
        # ```
        def self.from_hash(hash_attrs : Hash(Symbol, DB::Any), *, with_primary_key : Bool = false)
          instance = allocate
          instance.initialize
          if with_primary_key
            instance._assign_attributes_with_primary_key(hash_attrs)
          else
            instance.attributes(hash_attrs)
          end
          instance
        end

        {% verbatim do %}
          macro finished
            {% unless table = @type.constant(:CQL_TABLE_NAME) %}
              {% singular = @type.name(generic_args: false).split("::").last.underscore %}
              {% table = if singular =~ /[^aeiou]y$/
                           singular[0..-2] + "ies"
                         elsif singular =~ /(s|x|z|ch|sh)$/
                           singular + "es"
                         else
                           singular + "s"
                         end.id.symbolize %}
            {% end %}

            # Return the table for the model: the `db_context` table, else the
            # pluralized, underscored type name (`OrderItem` => `:order_items`)
            # - **@return** [Symbol] The table
            # **Example** Fetching the table
            # ```
            # User.table
            # ```
            def self.table
              @@table || {{table}}
            end

            # Schema constants initialize lazily, so a model without `db_context`
            # finds its schema at compile time: the one `CQL::Schema.define` block,
            # in its enclosing namespaces or at the top level, that declares its table.
            {% table_name = table.id %}
            {% unless schema = @type.constant(:CQL_SCHEMA_CONTEXT) %}
              {% namespaces = @type.name(generic_args: false).split("::")[0...-1] %}
              {% declaring_schemas = [] of StringLiteral %}
              {% for depth in (0..namespaces.size) %}
                {% prefix = namespaces[0...(namespaces.size - depth)].map { |namespace| "::" + namespace }.join("") %}
                {% scope = prefix.empty? ? @top_level : parse_type(prefix).resolve? %}
                {% for name in scope.constants %}
                  {% definition = scope.constant(name) %}
                  {% defines_with_block = definition.is_a?(Call) && definition.name == "define" && definition.block %}
                  {% defines_schema = defines_with_block && definition.receiver.is_a?(Path) && definition.receiver.resolve? == CQL::Schema %}
                  {% body = defines_schema ? definition.block.body : nil %}
                  {% declarations = body.is_a?(Expressions) ? body.expressions : [body] %}
                  {% table_calls = declarations.select { |declaration| declaration.is_a?(Call) && declaration.name == "table" && declaration.args.first.is_a?(SymbolLiteral) } %}
                  {% declares_table = table_calls.any? { |table_call| table_call.args.first.id == table_name } %}
                  {% declaring_schemas << prefix + "::" + name.stringify if declares_table %}
                {% end %}
              {% end %}
              {% schema = declaring_schemas.size == 1 ? declaring_schemas.first : nil %}
              {% unless schema %}
                {% model = @type.name %}
                {% message = if declaring_schemas.empty?
                               "CQL schema mapping error in #{model}: no `CQL::Schema.define` block declares table `#{table_name}`. Declare the table in a schema, or add `db_context MySchema, :#{table_name}` to #{model}."
                             else
                               "CQL schema mapping error in #{model}: schemas #{declaring_schemas.map { |schema_path| "`#{schema_path.id}`" }.join(", ").id} all declare table `#{table_name}`. Add `db_context <one of them>, :#{table_name}` to #{model} to pick one."
                             end %}
              {% end %}
            {% end %}

            # Return the schema for the model: the `db_context` schema, else the
            # schema whose `define` block declares the model's table
            # - **@return** [CQL::Schema] The schema
            #
            # **Example** Fetching the schema
            #
            # ```
            # User.schema
            # ```
            def self.schema
              {% if schema %}
                @@schema || {{schema.id}}
              {% else %}
                @@schema || raise CQL::ActiveRecord::SchemaMappingError.new({{message}})
              {% end %}
            end

            {% if schema %}
              {% getter_types = {} of String => String %}
              {% for method in @type.methods %}
                {% if method.args.empty? && !method.name.ends_with?("=") && method.return_type %}
                  {% key_columns = @type.constant(:CQL_PRIMARY_KEY_COLUMNS) %}
                  {% if method.name == "id" && @type.constant(:CQL_PRIMARY_KEY_TYPE) && !(key_columns && key_columns.includes?(:id)) %}
                    {% return_type = @type.constant(:CQL_PRIMARY_KEY_TYPE).stringify + " | ::Nil" %}
                  {% else %}
                    {% return_type = method.return_type.stringify %}
                    {% parts = return_type.split("|").map(&.strip).reject { |part| part == "::Nil" || part == "Nil" } %}
                    {% node = parts.size == 1 && parts[0] =~ /\A(::)?[A-Z]\w*(::[A-Z]\w*)*\z/ ? parse_type(parts[0]) : nil %}
                    {% resolved = node.is_a?(Path) ? node.resolve? : nil %}
                    # An enum is stored as a name or a number (`CQL::EnumStorage`)
                    {% if resolved && resolved < ::Enum %}
                      {% return_type = "Enum" %}
                    {% end %}
                  {% end %}
                  {% getter_types[method.name] = return_type %}
                {% end %}
              {% end %}

              if ENV["CQL_VALIDATE_SCHEMA_MAPPINGS"]? == "1"
                CQL::ActiveRecord::SchemaValidator.validate_model!(
                  {{@type.name.stringify}},
                  {{schema.id}},
                  {{table}},
                  {
                    {% for name, type in getter_types %}
                      {{name.stringify}} => {{type}},
                    {% end %}
                  } of String => String,
                  primary_key: {{@type.constant(:CQL_PRIMARY_KEY_COLUMNS) || @type.constant(:CQL_PRIMARY_KEY_COLUMN) || :id}}
                )
              end
            {% end %}
          end
        {% end %}
      end
    end
  end
end
