module CQL::ActiveRecord::Relations
  # Base module providing common functionality for all relation types
  # This module establishes consistent patterns for error handling,
  # type safety, and shared behaviors across different association types.
  module BaseRelation
    # Common exception types for relation operations
    class RelationError < CQL::Error; end

    class AssociationNotFound < RelationError; end

    class InvalidAssociation < RelationError; end

    class UnsavedRecord < RelationError; end

    # Safely retrieves the primary key, raising appropriate error if nil
    # - **param** : record (T) - The record to get ID from
    # - **return** : Pk - The primary key value
    # - **raise** : UnsavedRecord if record has no ID
    macro safe_id(record, pk_type)
      %id = {{record}}.id
      raise UnsavedRecord.new("Cannot operate on unsaved record") if %id.nil?
      %id.as({{pk_type}})
    end

    # The id of a saved target *record*, in the target's own key type (which may differ from the owner's).
    # - **raise** : UnsavedRecord if the record has no id
    macro target_record_id(record)
      ({{record}}.id || raise UnsavedRecord.new("Cannot operate on unsaved record"))
    end

    # Safely retrieves a foreign key value with proper error handling
    # - **param** : record (T) - The record to get foreign key from
    # - **param** : key (Symbol) - The foreign key field name
    # - **return** : Pk - The foreign key value
    # - **raise** : InvalidAssociation if foreign key is nil
    macro safe_foreign_key(record, key, pk_type)
      %fk = {{record}}.{{key.id}}
      raise InvalidAssociation.new("Foreign key {{key.id}} cannot be nil") if %fk.nil?
      %fk.as({{pk_type}})
    end

    # Generates underscore naming for associations
    # - **param** : class_name (String) - The class name to convert
    # - **return** : String - The underscored version
    macro underscore_name(class_name)
      {{class_name}}.gsub(/([A-Z])/, "_\\1").downcase.lstrip('_')
    end

    # Raises UnsavedRecord unless *record* has a row; a soft-deleted record keeps its row, so it may be associated
    macro ensure_saved(record)
      {{record}} = {{record}}.with_binding(binding)
      if {{record}}.new_record?
        raise UnsavedRecord.new("Record must be saved before association operations")
      end
    end

    # Safe database operation wrapper with consistent error handling
    # - **param** : operation (Block) - The database operation to execute
    # - **return** : T - The result of the operation
    # - **raise** : RelationError on database errors, with the original error as its `cause`; the
    #   message names only the error class, since a driver message can quote row values
    macro safe_db_operation(&block)
      begin
        {{block.body}}
      rescue ex : DB::Error
        raise RelationError.new("Database operation failed (#{ex.class.name})", cause: ex)
      rescue ex : CQL::Schema::ConnectionError
        raise RelationError.new("Connection error (#{ex.class.name})", cause: ex)
      end
    end

    # Deletes a dependent record with its `delete!` and raises RelationError when that returns
    # false (a callback halted it), so the owner's delete rolls back instead of orphaning it. An
    # already soft-deleted record counts as deleted: association loads include it, and its
    # `delete!` leaves it alone.
    macro destroy_dependent(record, association)
      %dependent = {{record}}
      unless (%dependent.responds_to?(:deleted?) && %dependent.deleted?) || safe_db_operation { %dependent.delete! }
        raise RelationError.new("Cannot delete record because dependent {{association.id}} could not be deleted")
      end
    end

    # Creates a query builder with proper error handling
    # - **param** : model_class (Class) - The model class to query
    # - **return** : CQL::Query - A configured query builder
    macro build_query(model_class)
      safe_db_operation do
        %query = CQL::Query.new({{model_class}}.on(binding).schema).from({{model_class}}.table)
        # A subclass of a single-table inheritance hierarchy reads only its own rows
        if %condition = {{model_class}}.cql_sti_condition
          %query.where(%condition)
        end
        %query
      end
    end
  end
end
