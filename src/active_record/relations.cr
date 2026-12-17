require "./relations/*"

module CQL
  module ActiveRecord
    module Relations
      macro included
        include CQL::ActiveRecord::Relations::HasMany
        include CQL::ActiveRecord::Relations::HasOne
        include CQL::ActiveRecord::Relations::BelongsTo
        include CQL::ActiveRecord::Relations::ManyToMany
        include CQL::ActiveRecord::Relations::Through
        include CQL::ActiveRecord::Relations::Polymorphic
        include CQL::ActiveRecord::Relations::Inverse
        include CQL::ActiveRecord::Relations::ParentWrites
        include CQL::ActiveRecord::Relations::Autosave
        include CQL::ActiveRecord::Relations::NestedAttributes
      end
    end
  end
end
