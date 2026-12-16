module CQL
  module ActiveRecord
    # Applies the `dependent:` strategies of a model's associations when a record is deleted.
    #
    # `has_many` and `has_one` register an association when it declares `dependent:`;
    # `many_to_many` always registers one, so deleting a record removes its join rows.
    # A `restrict_with_error` association is checked before anything is deleted; the others
    # run in declaration order, in the same transaction as the record's own delete.
    module Dependents
      macro included
        RESTRICTING_ASSOCIATIONS = [] of Symbol
        DEPENDENT_ASSOCIATIONS   = [] of Symbol

        # A subclass registers its own associations; it applies its ancestors' first, then its own.
        macro inherited
          RESTRICTING_ASSOCIATIONS = [] of Symbol
          DEPENDENT_ASSOCIATIONS   = [] of Symbol
        end

        # Registers an association whose records prevent deleting the owner.
        macro restrict_delete_by(name)
          \{% @type.constant(:RESTRICTING_ASSOCIATIONS) << name %}
        end

        # Registers an association whose `dependent:` strategy runs when the owner is deleted.
        macro apply_on_delete(name)
          \{% @type.constant(:DEPENDENT_ASSOCIATIONS) << name %}
        end

        # Whether `delete!` applies `dependent:` strategies. Bulk deletes go record by record then,
        # so the strategies run.
        def self.delete_applies_dependents? : Bool
          \{{ ([@type] + @type.ancestors).any? { |type| !type.module? && type.has_constant?(:DEPENDENT_ASSOCIATIONS) && !(type.constant(:RESTRICTING_ASSOCIATIONS).empty? && type.constant(:DEPENDENT_ASSOCIATIONS).empty?) } }}
        end

        # Raises `RelationError` when a `restrict_with_error` association still has records.
        private def check_delete_restrictions : Nil
          \{% begin %}
          \{% chain = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:RESTRICTING_ASSOCIATIONS) } %}
          \{% names = [] of Nil %}
          \{% for index in (1..chain.size) %}
            \{% names = names + chain[chain.size - index].constant(:RESTRICTING_ASSOCIATIONS) %}
          \{% end %}
          without_strict_loading do
            \{% for name in names.uniq %}
              handle_\{{name.id}}_dependency
            \{% end %}
          end
          \{% end %}
        end

        # Applies each registered strategy and then deletes the row with the block, in one
        # transaction (a savepoint when one is already open), and returns the block's result.
        private def delete_with_dependents(& : -> Bool) : Bool
          \{% begin %}
          \{% chain = ([@type] + @type.ancestors).select { |type| !type.module? && type.has_constant?(:DEPENDENT_ASSOCIATIONS) } %}
          \{% names = [] of Nil %}
          \{% for index in (1..chain.size) %}
            \{% names = names + chain[chain.size - index].constant(:DEPENDENT_ASSOCIATIONS) %}
          \{% end %}
          \{% if names.empty? %}
            yield
          \{% else %}
            deleted = false
            persistence_schema.transaction do
              without_strict_loading do
                \{% for name in names.uniq %}
                  handle_\{{name.id}}_dependency
                \{% end %}
              end
              deleted = yield
            end
            deleted
          \{% end %}
          \{% end %}
        end
      end
    end
  end
end
