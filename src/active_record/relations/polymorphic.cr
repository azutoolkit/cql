require "./base_relation"

module CQL::ActiveRecord::Relations
  # `belongs_to :commentable, polymorphic: [Post, Photo]`: a record that belongs to a row of one of several models,
  # named by two columns, `commentable_id` and `commentable_type`. The type column holds the model's
  # `polymorphic_name` (its class name unless the model says otherwise), and the reader returns a union of the
  # listed models, so every model it can return is known when the program compiles.
  #
  # The other side is `has_many :comments, Comment, as: :commentable` (or `has_one ..., as:`), which reads the
  # records whose two columns name it.
  module Polymorphic
    macro included
      # The value a polymorphic association writes in its type column for this model: its class name.
      # Define `def self.polymorphic_name : String` in the model to store another (the rows written before keep
      # theirs).
      def self.polymorphic_name : String
        name
      end
    end

    # :nodoc:
    # What `belongs_to` expands to when given `polymorphic:`.
    macro cql_belongs_to_polymorphic(assoc, types, foreign_key, foreign_type)
      {% unless assoc.is_a?(SymbolLiteral) %}
        {{ raise "CQL belongs_to error in #{@type}: association name must be a symbol literal, for example `belongs_to :commentable, polymorphic: [Post, Photo]`." }}
      {% end %}
      {% unless (types.is_a?(ArrayLiteral) || types.is_a?(TupleLiteral)) && !types.empty? && types.all?(&.is_a?(Path)) %}
        {{ raise "CQL belongs_to error in #{@type}: `polymorphic:` for `#{assoc.id}` lists the models it can belong to, for example `polymorphic: [Post, Photo]`, got #{types}." }}
      {% end %}
      {% foreign_key = "#{assoc.id}_id".id.symbolize if foreign_key.is_a?(NilLiteral) %}
      {% foreign_type = "#{assoc.id}_type".id.symbolize if foreign_type.is_a?(NilLiteral) %}
      {% unless foreign_key.is_a?(SymbolLiteral) && foreign_type.is_a?(SymbolLiteral) %}
        {{ raise "CQL belongs_to error in #{@type}: foreign_key and foreign_type of `#{assoc.id}` must be symbol literals, for example `foreign_type: :commentable_kind`." }}
      {% end %}
      {% union = types.map(&.stringify).join(" | ").id %}
      {% key_method = @type.methods.find { |method| method.name == foreign_key.id.stringify && method.args.empty? } %}
      {% unless key_method && key_method.return_type %}
        {{ raise "CQL belongs_to error in #{@type}: polymorphic `#{assoc.id}` needs a typed `#{foreign_key.id}` declared before it, for example `property #{foreign_key.id} : Int64?`." }}
      {% end %}
      {% key_type = key_method.return_type %}

      module ::CQL::ActiveRecord::AssociationRegistry::{{@type.name.gsub(/::/, "__").id}}__polymorphic__{{assoc.id}}
        KIND = :polymorphic
        OWNER = {{@type}}
        TARGETS = { {{ types.splat }} }
        ASSOCIATION = {{assoc}}
        FOREIGN_KEY = {{foreign_key}}
        FOREIGN_TYPE = {{foreign_type}}
      end

      @[DB::Field(ignore: true)]
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_cached_{{assoc.id}} : {{union}} | Nil = nil
      @[DB::Field(ignore: true)]
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_{{assoc.id}}_loaded : Bool = false
      @[DB::Field(ignore: true)]
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_{{assoc.id}}_type : String? = nil
      @[DB::Field(ignore: true)]
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_{{assoc.id}}_id : {{ key_type }} | Nil = nil

      # The record `{{foreign_type.id}}` and `{{foreign_key.id}}` name, one of {{types.map(&.stringify).join(", ").id}};
      # nil when either is nil or no row has that key. Read once and kept while both columns stay the same; a type
      # that names none of those models raises `InvalidAssociation`.
      def {{assoc.id}} : {{union}} | Nil
        type_name = @{{foreign_type.id}}
        id = @{{foreign_key.id}}
        return @_cached_{{assoc.id}} if @_{{assoc.id}}_loaded && @_{{assoc.id}}_type == type_name && @_{{assoc.id}}_id == id
        record = if type_name.nil? || id.nil?
                   nil
                 else
                   CQL::ActiveRecord::StrictLoading.check(self, {{assoc.id.stringify}})
                   safe_db_operation { self.class._find_{{assoc.id}}(type_name, id, binding) }
                 end
        _set_preloaded_{{assoc.id}}(record)
        record
      end

      # Points `{{assoc.id}}` at *record* (saved), or at nothing: sets `{{foreign_key.id}}` and `{{foreign_type.id}}`.
      def {{assoc.id}}=(record : {{union}} | Nil)
        if record.nil?
          @{{foreign_key.id}} = nil
          @{{foreign_type.id}} = nil
        else
          ensure_saved(record)
          @{{foreign_key.id}} = target_record_id(record)
          # The listed model's name, also for a record of a subclass of it
          @{{foreign_type.id}} = case record
            {% for type in types %}
              in {{type}} then {{type}}.polymorphic_name
            {% end %}
          end
        end
        _set_preloaded_{{assoc.id}}(record)
        record
      end

      # Whether the record was read (or preloaded, or assigned) and kept.
      def {{assoc.id}}_loaded? : Bool
        @_{{assoc.id}}_loaded
      end

      # Forgets the kept record and reads it again.
      def reload_{{assoc.id}} : {{union}} | Nil
        _forget_{{assoc.id}}_association
        {{assoc.id}}
      end

      # :nodoc:
      def _forget_{{assoc.id}}_association : Nil
        @_cached_{{assoc.id}} = nil
        @_{{assoc.id}}_loaded = false
      end

      # :nodoc:
      def _set_preloaded_{{assoc.id}}(record : {{union}} | Nil) : Nil
        @_cached_{{assoc.id}} = record
        @_{{assoc.id}}_loaded = true
        @_{{assoc.id}}_type = @{{foreign_type.id}}
        @_{{assoc.id}}_id = @{{foreign_key.id}}
      end

      # :nodoc:
      # The {{types.map(&.stringify).join(" or ").id}} that *type_name* and *id* name.
      def self._find_{{assoc.id}}(type_name : String, id, binding : CQL::Binding?) : {{union}} | Nil
        case type_name
        {% for type in types %}
          when {{type}}.polymorphic_name then {{type}}.on(binding).find?(id)
        {% end %}
        else
          _refuse_{{assoc.id}}_type(type_name)
        end
      end

      # :nodoc:
      def self._refuse_{{assoc.id}}_type(type_name : String) : NoReturn
        raise InvalidAssociation.new("#{name}##{{{foreign_type.id.stringify}}} is #{type_name.inspect}, which names none of " \
                                     "the models `{{assoc.id}}` lists: {{types.map(&.stringify).join(", ").id}}")
      end

      # :nodoc:
      # Preloads `{{assoc.id}}`; its records are of several models, so nothing is preloaded below it.
      def self._preload_tree_{{assoc.id}}(records : Array(self), rest : Array(Array(Symbol))) : Nil
        _preload_{{assoc.id}}(records)
      end

      # Loads `{{assoc.id}}` for *records*: one statement per listed model that some record names, per *chunk_size*
      # keys.
      def self._preload_{{assoc.id}}(records : Array(self), chunk_size : Int32 = {{types[0]}}.adapter.dialect.max_bind_params - 1) : Nil
        binding = preload_binding(records)
        strict = records.any?(&.strict_loading?) || nil
        known = [{% for type in types %}{{type}}.polymorphic_name, {% end %}] of String
        records.each do |record|
          type_name = record.{{foreign_type.id}}
          next if type_name.nil? || record.{{foreign_key.id}}.nil? || known.includes?(type_name)
          _refuse_{{assoc.id}}_type(type_name)
        end
        found = {} of String => {{union}}
        {% for type in types %}
          keys = records.compact_map { |record| record.{{foreign_key.id}} if record.{{foreign_type.id}} == {{type}}.polymorphic_name }.uniq!
          CQL::ActiveRecord::IdChunks.each(keys, chunk_size) do |chunk|
            {{type}}.on(binding).strict_loading(strict).query.where_primary_key(chunk).all.each do |target|
              found["#{{{type}}.polymorphic_name}:#{target.id}"] = target
            end
          end
        {% end %}
        records.map! do |record|
          type_name = record.{{foreign_type.id}}
          id = record.{{foreign_key.id}}
          record._set_preloaded_{{assoc.id}}(type_name.nil? || id.nil? ? nil : found["#{type_name}:#{id}"]?)
          record
        end
      end
    end
  end
end
