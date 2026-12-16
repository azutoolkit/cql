module CQL::ActiveRecord::Relations
  # `accepts_nested_attributes_for :posts`: a `posts_attributes=` writer that builds, changes and deletes the records
  # of a `has_many ..., autosave: true` association from rows of attributes, for the owner's next `save` to write in
  # its transaction.
  module NestedAttributes
    # :nodoc:
    # A nested `_destroy` whose delete raised a relation error (`dependent: :restrict_with_error`, or one from the
    # record's destroy callbacks), turned into an error on the association by the owner's save.
    class DeleteRefused < BaseRelation::RelationError; end

    # :nodoc:
    # Whether a `_destroy` value means yes: true, 1, or "1" / "true" (as a form sends it).
    def self.truthy?(value : DB::Any) : Bool
      case value
      when Bool   then value
      when Int    then value == 1
      when String then value == "1" || value.downcase == "true"
      else             false
      end
    end

    # Defines `<name>_attributes=(rows : Array(Hash(Symbol, DB::Any)))` for the `has_many` association *name*,
    # which must be declared before it with `autosave: true`:
    #
    # - a row without `:id` builds a record with its attributes (skipped when *reject_if*, a
    #   `Proc(Hash(Symbol, DB::Any), Bool)`, answers true for them);
    # - a row with `:id` changes that record, which must be one of the owner's (`CQL::RecordNotFound` otherwise);
    # - with *allow_destroy*, a row with a true `:_destroy` (true, 1, "1", "true") deletes that record, or is skipped
    #   when it has no `:id`;
    # - more rows than *limit* raise `ArgumentError`.
    #
    # Nothing is written until the owner's `save`, which writes all of it in one transaction, or none of it when a
    # record is not saved (`save` is false and the owner has an error on *name*).
    #
    # ```
    # class User
    #   has_many :posts, Post, foreign_key: :user_id, autosave: true
    #   accepts_nested_attributes_for :posts, allow_destroy: true, reject_if: ->(row : Hash(Symbol, DB::Any)) { row[:title]?.nil? }
    # end
    #
    # user.posts_attributes = [
    #   {:title => "New"} of Symbol => DB::Any,
    #   {:id => 4_i64, :title => "Renamed"} of Symbol => DB::Any,
    #   {:id => 5_i64, :_destroy => true} of Symbol => DB::Any,
    # ]
    # user.save!
    # ```
    macro accepts_nested_attributes_for(name, allow_destroy = false, reject_if = nil, limit = nil)
      {% unless @type.has_method?("_cql_autosave_#{name.id}") && @type.has_method?("#{name.id}_loaded?") && !@type.class.has_method?("_cql_many_to_many_#{name.id}") %}
        {% raise "CQL accepts_nested_attributes_for error in #{@type}: `#{name.id}` needs `has_many :#{name.id}, ..., autosave: true` declared before it." %}
      {% end %}
      {% unless allow_destroy == true || allow_destroy == false %}
        {% raise "CQL accepts_nested_attributes_for error in #{@type}: `allow_destroy:` for `#{name.id}` is true or false, got #{allow_destroy}." %}
      {% end %}

      # Builds, changes and deletes `{{ name.id }}` from *rows* for the next `save` (see `accepts_nested_attributes_for`).
      def {{ name.id }}_attributes=(rows : Array(Hash(Symbol, DB::Any)))
        {% if reject_if %}
          reject = ({{ reject_if }}).as(Proc(Hash(Symbol, DB::Any), Bool))
        {% else %}
          reject = nil
        {% end %}
        {{ name.id }}._assign_nested(rows, {{ allow_destroy }}, {{ limit }}, reject)
      end
    end
  end
end
