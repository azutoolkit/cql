module CQL::ActiveRecord::Relations
  # The inverse of a `has_many` or `has_one`: the target's `belongs_to` back to the owner. A record the association
  # loads, preloads or builds gets that `belongs_to` set to the owner, so `user.posts.first.user` runs no query
  # (and, for class models, is the same object as `user`).
  #
  # It is found when the program compiles: the target's only `belongs_to` with the association's foreign key that
  # leads back to the owner (for `as:`, the polymorphic `belongs_to` of that name). `inverse_of: :name` names it,
  # `inverse_of: false` turns it off. A struct owner sets none: a record would keep a copy of it that goes stale.
  module Inverse
    # :nodoc:
    # Defines `_inverse_<name>`, which gives *record* its association back to this record.
    macro cql_inverse_method(name, type, fk, polymorphic_as, inverse_of)
      {% unless inverse_of == nil || inverse_of == false || inverse_of.is_a?(SymbolLiteral) %}
        {{ raise "CQL association error in #{@type}: `inverse_of:` for `#{name.id}` names the target's belongs_to, such as :user, or is false to turn the inverse off, got #{inverse_of}." }}
      {% end %}
      {% if @type.struct? && inverse_of.is_a?(SymbolLiteral) %}
        {{ raise "CQL association error in #{@type}: `inverse_of: #{inverse_of}` for `#{name.id}`: #{@type} is a struct, and a record would keep a copy of it that goes stale, so a struct owner sets no inverse. Remove `inverse_of:`." }}
      {% end %}

      # :nodoc:
      # *record* with its association back to this record set, when `{{name.id}}` has an inverse; returned, since a
      # struct record is passed as a copy.
      def _inverse_{{name.id}}(record : {{type}}) : {{type}}
        {% if inverse_of == false || @type.struct? %}
          record
        {% else %}
          \{% begin %}
          \{% owner = {{@type}} %}
          \{% target = {{type}}.resolve %}
          \{% found = [] of Nil %}
          \{% for constant in ::CQL::ActiveRecord::AssociationRegistry.constants %}
            \{% meta = ::CQL::ActiveRecord::AssociationRegistry.constant(constant).resolve %}
            \{% kind = meta.constant(:KIND) %}
            \{% if meta.constant(:OWNER).resolve == target && (kind == :belongs_to || kind == :polymorphic) %}
              \{% listed = kind == :polymorphic ? meta.constant(:TARGETS) : [meta.constant(:TARGET)] %}
              \{% leads_back = false %}
              \{% for path in listed %}
                \{% written = path.stringify %}
                \{% scopes = written.starts_with?("::") ? [] of Nil : target.name(generic_args: false).split("::") %}
                \{% for depth in (0..scopes.size) %}
                  \{% prefix = scopes[0...(scopes.size - depth)].map { |scope| "::" + scope }.join("") %}
                  \{% if parse_type(prefix + (written.starts_with?("::") ? written : "::" + written)).resolve? == owner %}
                    \{% leads_back = true %}
                  \{% end %}
                \{% end %}
              \{% end %}
              {% if inverse_of %}
                \{% if meta.constant(:ASSOCIATION) == {{inverse_of}} %}
                  \{% unless leads_back %}
                    \{% raise "CQL association error in #{owner}: `inverse_of: {{inverse_of.id}}` for `{{name.id}}` names #{target}'s `{{inverse_of.id}}`, which does not lead back to #{owner}." %}
                  \{% end %}
                  {% if polymorphic_as %}
                    \{% unless kind == :polymorphic && {{inverse_of}} == {{polymorphic_as}} %}
                      \{% raise "CQL association error in #{owner}: `inverse_of: {{inverse_of.id}}` for `{{name.id}}` names #{target}'s `{{inverse_of.id}}`, but `{{name.id}}` is `as: {{polymorphic_as.id}}`, so its inverse is the polymorphic belongs_to `{{polymorphic_as.id}}`." %}
                    \{% end %}
                  {% else %}
                    \{% unless kind == :belongs_to && meta.constant(:FOREIGN_KEY).id.stringify == {{fk.id.stringify}} %}
                      \{% raise "CQL association error in #{owner}: `inverse_of: {{inverse_of.id}}` for `{{name.id}}` names #{target}'s `{{inverse_of.id}}`, whose key is not `{{name.id}}`'s `{{fk.id}}`." %}
                    \{% end %}
                  {% end %}
                  \{% found << meta %}
                \{% end %}
              {% elsif polymorphic_as %}
                \{% if kind == :polymorphic && meta.constant(:ASSOCIATION) == {{polymorphic_as}} && leads_back %}
                  \{% found << meta %}
                \{% end %}
              {% else %}
                \{% if kind == :belongs_to && meta.constant(:FOREIGN_KEY).id.stringify == {{fk.id.stringify}} && leads_back %}
                  \{% found << meta %}
                \{% end %}
              {% end %}
            \{% end %}
          \{% end %}
          {% if inverse_of %}
            \{% if found.empty? %}
              \{% raise "CQL association error in #{owner}: `inverse_of: {{inverse_of.id}}` for `{{name.id}}` names no belongs_to of #{target}." %}
            \{% end %}
          {% end %}
          \{% inverse = found.size == 1 ? found[0].constant(:ASSOCIATION) : nil %}
          \{% if inverse && target.methods.any? { |method| method.name == "_set_preloaded_" + inverse.id.stringify } %}
            record._set_preloaded_\{{ inverse.id }}(self)
          \{% elsif inverse && {{ inverse_of ? true : false }} %}
            \{% raise "CQL association error in #{owner}: `inverse_of: {{inverse_of.id}}` for `{{name.id}}` names #{target}'s `{{inverse_of.id}}`, which keeps no record (`cache: false`)." %}
          \{% end %}
          \{% end %}
          record
        {% end %}
      end
    end
  end
end
