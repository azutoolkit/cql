module CQL::ActiveRecord::Relations
  # `autosave: true` on `belongs_to`, `has_one` and `has_many`: saving a record also saves the associated records it
  # holds, in the same transaction, so a new record and its new parents or children are saved with one `save`.
  #
  # Saved: the associated records the reader, the writer or the collection holds (assigned, built or already read),
  # each when it is new or when it has unsaved changes (a model without `DirtyTracking` has no way to say, so a held
  # record of it is saved every time). A `belongs_to` parent is saved before the record, so its new id is the
  # foreign key written; a `has_one` child, or a `has_many` collection's built then loaded records, after it,
  # pointed at the record's id. Each is saved with `save`, its callbacks and validations included; one that is not
  # saved stops the save (`save` is false, `save!` raises `RecordNotSaved`) with an error on the association (`post
  # is invalid: title must be present`), its own errors staying on it, and the save's transaction is rolled back,
  # with the records saved before. Only `save` and `save!` autosave: `create!` and `update!` run no callbacks.
  #
  # Two class records that autosave each other are saved once each: a record does not save the one that is saving
  # it.
  module Autosave
    macro included
      # :nodoc:
      @[DB::Field(ignore: true)]
      @[JSON::Field(ignore: true)]
      @[YAML::Field(ignore: true)]
      @_cql_autosaving : Bool = false

      # :nodoc:
      # Whether this record is saving the records it autosaves, so they do not save it again.
      def _cql_autosaving? : Bool
        @_cql_autosaving
      end
    end

    # :nodoc:
    # Whether autosave saves *record*: new, or changed when it tracks changes, and not already saving its own.
    def self.pending?(record) : Bool
      return false if record._cql_autosaving?
      return true if record.new_record?
      record.responds_to?(:changed?) ? record.changed? : true
    end

    # :nodoc:
    # The error the owner gets on its association *name* when *record* was not saved.
    def self.not_saved(errors : ::CQL::Errors, name : Symbol, record) : Nil
      reasons = record.errors.map(&.message)
      errors.add(name, reasons.empty? ? "#{name} could not be saved" : "#{name} is invalid: #{reasons.join(", ")}", :invalid)
    end

    # :nodoc:
    # Saves *record* (with `save`, so its callbacks and validations run) marked as saving its own, so that it does not
    # save this record back. A struct record is a copy: the saved one is set back by the caller.
    macro cql_autosave(record, name)
      begin
        %autosaving = @_cql_autosaving
        @_cql_autosaving = true
        %saved = begin
          {{record}}.save
        ensure
          @_cql_autosaving = %autosaving
        end
        CQL::ActiveRecord::Relations::Autosave.not_saved(errors, {{name}}, {{record}}) unless %saved
        %saved
      end
    end

    # :nodoc:
    macro cql_autosave_belongs_to(assoc, foreign_key, keyed)
      around_save :_cql_autosave_{{assoc.id}}

      # The parent the reader would answer: held, and still the one the key names (a key set by hand since wins).
      private def _cql_held_{{assoc.id}}
        record = @_cached_{{assoc.id}}
        return nil unless @_{{assoc.id}}_loaded && record
        {% if keyed %}
          @_{{assoc.id}}_key == @{{foreign_key.id}} ? record : nil
        {% else %}
          record.id == @{{foreign_key.id}} || (record.new_record? && @{{foreign_key.id}}.nil?) ? record : nil
        {% end %}
      end

      # The parent first, so its id is the key this record writes; one that is not saved rolls the save back.
      # When the save does not finish or is rolled back, the parent and the key go back to what they were: a struct
      # parent's copy would keep an id its rolled-back insert gave it.
      private def _cql_autosave_{{assoc.id}}(&) : Nil
        held = @_cached_{{assoc.id}}
        key = @{{foreign_key.id}}
        {% if keyed %}held_key = @_{{assoc.id}}_key{% end %}
        finished = false
        begin
          if record = _cql_held_{{assoc.id}}
            if CQL::ActiveRecord::Relations::Autosave.pending?(record)
              record = record.with_binding(binding)
              saved = cql_autosave record, {{assoc}}
              @_cached_{{assoc.id}} = record
              # Undoes the parents saved before this one too
              raise DB::Rollback.new unless saved
              # Also when a later step or an outer transaction rolls back (over anything assigned since, as for any
              # rolled-back change). A struct record's hook would hold a copy, so only a class record gets one; a parent
              # saved by hand is not this save's to undo, so its key is not put back.
              {% unless @type.struct? %}
                persistence_schema.on_rollback do
                  @_cached_{{assoc.id}} = held
                  @{{foreign_key.id}} = key
                  {% if keyed %}@_{{assoc.id}}_key = held_key{% end %}
                end
              {% end %}
            end
            unless record.new_record?
              @{{foreign_key.id}} = record.id!
              {% if keyed %}@_{{assoc.id}}_key = @{{foreign_key.id}}{% end %}
            end
          end
          yield
          finished = true
        ensure
          unless finished
            @_cached_{{assoc.id}} = held
            @{{foreign_key.id}} = key
            {% if keyed %}@_{{assoc.id}}_key = held_key{% end %}
          end
        end
      end
    end

    # :nodoc:
    macro cql_autosave_has_one(name)
      after_save :_cql_autosave_{{name.id}}

      # The child after this record, pointed at its id (with `DirtyTracking`, a key that pointed elsewhere is a
      # change to save). One that is not saved rolls this record's write back.
      private def _cql_autosave_{{name.id}} : Nil
        record = @_cached_{{name.id}}
        return unless @_{{name.id}}_loaded && record && !record._cql_autosaving?
        attached = _inverse_{{name.id}}(_attach_{{name.id}}(record, id!))
        saved = !CQL::ActiveRecord::Relations::Autosave.pending?(attached) || cql_autosave(attached, {{name}})
        @_cached_{{name.id}} = attached
        raise DB::Rollback.new unless saved
      end
    end

    # :nodoc:
    macro cql_autosave_has_many(name)
      after_save :_cql_autosave_{{name.id}}

      # The records built on the collection, then the loaded ones that changed, after this record and pointed at its
      # id, then the deletions nested attributes asked for. One that is not saved or deleted rolls this record's write
      # back.
      private def _cql_autosave_{{name.id}} : Nil
        collection = @{{name.id}}
        return unless collection
        saved = begin
          collection._autosave(persistence_schema, id!) do |record|
            next {true, record} unless CQL::ActiveRecord::Relations::Autosave.pending?(record)
            {cql_autosave(record, {{name}}), record}
          end
        rescue ex : CQL::ActiveRecord::Relations::NestedAttributes::DeleteRefused
          errors.add({{name}}, "{{name.id}} could not be deleted: #{ex.message}", :invalid)
          false
        end
        return if saved
        # A failed save already said why; a nested `_destroy` whose delete answered false did not
        errors.add({{name}}, "{{name.id}} could not be deleted", :invalid) unless errors.include?({{name}})
        raise DB::Rollback.new
      end
    end

    # :nodoc:
    macro cql_autosave_many_to_many(name)
      after_save :_cql_autosave_{{name.id}}

      # The records built or added with `<<`, linked to this record once saved, then the loaded ones that changed.
      # One that is not saved rolls this record's write back.
      private def _cql_autosave_{{name.id}} : Nil
        collection = @_{{name.id}}
        return unless collection
        saved = collection._autosave(persistence_schema, id!) do |record|
          next {true, record} unless CQL::ActiveRecord::Relations::Autosave.pending?(record)
          {cql_autosave(record, {{name}}), record}
        end
        raise DB::Rollback.new unless saved
      end
    end
  end
end
