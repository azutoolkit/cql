module CQL
  module ActiveRecord
    class SchemaMappingError < CQL::Error; end

    module SchemaValidator
      extend self

      def validate_model!(
        model_name : String,
        schema : CQL::Schema,
        table_name : Symbol,
        getter_types : Hash(String, String),
        primary_key : Symbol | Array(Symbol) = :id,
      ) : Nil
        table = schema.tables[table_name]?
        unless table
          raise SchemaMappingError.new(
            "CQL schema mapping error in #{model_name}: table `#{table_name}` is not defined in schema `#{schema.name}`."
          )
        end

        validate_primary_key!(model_name, table_name, table, primary_key)

        table.columns.each do |column_name, column|
          # A plain `id` column on a table keyed elsewhere is not what the model's `id` reads
          next if column_name == :id && primary_key != :id && !composite_key_column?(primary_key, :id)
          # A composite key's columns are ordinary properties; `id` is the key tuple unless one of them is named so
          getter_name = column_name == primary_key ? "id" : column_name.to_s
          getter_type = getter_types[getter_name]?

          next unless getter_type

          expected_type = normalize_type(column.model_type)
          actual_type = normalize_type(getter_type)

          unless compatible_type?(expected_type, actual_type)
            raise SchemaMappingError.new(
              "CQL schema mapping error in #{model_name}: schema column `#{table_name}.#{column_name}` type #{expected_type} does not match model getter `#{getter_name}` type #{actual_type}. Update the schema column or the model property type."
            )
          end

          # Nilability is intentionally not enforced here. Active Record models
          # commonly allow nil while a record is transient and before database
          # defaults, primary keys, or foreign keys are assigned.
        end
      end

      private def composite_key_column?(primary_key : Symbol | Array(Symbol), name : Symbol) : Bool
        primary_key.is_a?(Array) && primary_key.includes?(name)
      end

      private def validate_primary_key!(model_name : String, table_name : Symbol, table : CQL::Table, primary_key : Array(Symbol)) : Nil
        declared = table.composite_primary_key || [table.primary_key.try(&.name) || :id]
        return if declared == primary_key

        raise SchemaMappingError.new(
          "CQL schema mapping error in #{model_name}: table `#{table_name}` declares primary key (#{declared.join(", ")}), but the model maps (#{primary_key.join(", ")}). Declare `db_context ..., primary_key: #{key_literal(declared)}` on the model, with one type per column in `Model(...)`."
        )
      end

      private def validate_primary_key!(model_name : String, table_name : Symbol, table : CQL::Table, primary_key : Symbol) : Nil
        if key = table.composite_primary_key
          raise SchemaMappingError.new(
            "CQL schema mapping error in #{model_name}: table `#{table_name}` declares the composite primary key (#{key.join(", ")}), and the model maps one key column: its updates and deletes by `#{primary_key}` alone would reach every row sharing that value. Declare `db_context ..., primary_key: #{key_literal(key)}` with `Model({...})` taking one type per column."
          )
        end
        declared = table.primary_key.try(&.name)
        return if declared.nil? || declared == primary_key

        raise SchemaMappingError.new(
          "CQL schema mapping error in #{model_name}: table `#{table_name}` declares primary key `#{declared}`, but the model maps `id` to `#{primary_key}`. Declare `db_context ..., primary_key: :#{declared}` on the model."
        )
      end

      private def key_literal(columns : Array(Symbol)) : String
        "[" + columns.map { |column| ":#{column}" }.join(", ") + "]"
      end

      private def normalize_type(type_name : String) : String
        type_name
          .split("|")
          .map(&.strip)
          .reject { |part| part == "Nil" || part == "::Nil" }
          .map { |part| part.starts_with?("::") ? part[2..] : part }
          .map { |part| TYPE_ALIASES.fetch(part, part) }
          .join(" | ")
      end

      # Getter types are written as the model spells them; schema columns use the resolved type.
      private TYPE_ALIASES = {"Bytes" => "Slice(UInt8)"}

      private ENUM_COLUMN_TYPES = %w[String Int8 Int16 Int32 Int64 UInt8 UInt16 UInt32 UInt64]

      private def compatible_type?(expected_type : String, actual_type : String) : Bool
        return true if expected_type == actual_type
        # An enum property is stored as its member's name or number
        return ENUM_COLUMN_TYPES.includes?(expected_type) if actual_type == "Enum"

        # UUIDs are stored as strings by the existing UUID model adapter path,
        # while the public model getter exposes UUID for type safety.
        expected_type == "String" && actual_type == "UUID"
      end
    end
  end
end
