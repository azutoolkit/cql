module CQL::ActiveRecord
  # Nested preloading: `preload(posts: :comments)` preloads a model's posts, then the comments of those posts, one
  # level at a time, each level with the queries its association's `_preload_<name>` runs.
  #
  # A preload is a path of association names, each name an association of the model the name before it leads to.
  # Every association that can be preloaded generates `_preload_tree_<name>` (preload it, then the rest of the paths
  # on the records it read) and `_preload_path_<name>` (check the rest of a path on its target model). The
  # dispatchers below find them by name when a model's preload is first used.
  module Preloading
    macro included
      {% verbatim do %}
        # :nodoc:
        # *path* checked against this model's associations, level by level: an `ArgumentError` names the first name
        # that is not an association of the model reached there, or an association that cannot be preloaded further.
        def self.cql_preload_path(path : Array(Symbol)) : Array(Symbol)
          head : Symbol = cql_association_name(path.first.to_s)
          return [head] of Symbol if path.size == 1
          rest = path[1..]
          {% begin %}
            case head
            {% for method in @type.class.methods %}
              {% if method.name.starts_with?("_preload_path_") %}
                when {{ method.name.stringify.gsub(/^_preload_path_/, "").id.symbolize }}
                  return ([head] of Symbol).concat({{ method.name.id }}(rest))
              {% end %}
            {% end %}
            end
          {% end %}
          raise ArgumentError.new("#{self}'s :#{head} cannot be preloaded, so nothing can be preloaded below it (:#{rest.join(", :")})")
        end

        # :nodoc:
        # Preloads *paths* (checked by `cql_preload_path`) for *records*: each first name once, then the rest of its
        # paths on the records it read. A name that cannot be preloaded (`cache: false`) is skipped.
        def self.cql_preload(records : Array(self), paths : Array(Array(Symbol))) : Nil
          return if records.empty?
          paths.map(&.first).uniq!.each do |head|
            rest = paths.compact_map { |path| path[1..] if path.size > 1 && path.first == head }
            {% begin %}
              case head
              {% for method in @type.class.methods %}
                {% if method.name.starts_with?("_preload_tree_") %}
                  when {{ method.name.stringify.gsub(/^_preload_tree_/, "").id.symbolize }}
                    {{ method.name.id }}(records, rest)
                {% end %}
              {% end %}
              end
            {% end %}
          end
        end
      {% end %}
    end

    # :nodoc:
    # The rest of a path below *owner*'s association *name*, checked on its *target* model. A struct target is
    # refused: nested preloading sets associations on the records it read, which a struct parent holds as copies.
    def self.nested_path(owner, name : Symbol, target : T.class, rest : Array(Symbol)) : Array(Symbol) forall T
      {% if T.struct? %}
        raise ArgumentError.new("#{owner}'s :#{name} leads to #{T}, a struct, so nothing can be preloaded below it")
      {% else %}
        T.cql_preload_path(rest)
      {% end %}
    end

    # :nodoc:
    # Preloads *rest* on *targets*, the records an association read, unless there is nothing to do. A record that
    # several parents share (one `belongs_to` target, a `through:` target) is preloaded once.
    def self.nested(targets : Array(T), rest : Array(Array(Symbol))) : Nil forall T
      {% unless T.struct? %}
        T.cql_preload(targets.uniq(&.object_id), rest) unless rest.empty? || targets.empty?
      {% end %}
    end
  end
end
