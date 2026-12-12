module CQL
  # :nodoc:
  # Derives names for `references`, `add_reference` and `create_join_table`. They are macros because a
  # name in the schema is a Symbol, which only exists at compile time.
  #
  # Only what regular English decides is derived (`user` / `users`, `category` / `categories`, `box` /
  # `boxes`). A word the rules could get wrong does not compile, and the error names the argument that
  # says it instead (`to:`, `column:`, `columns:`): a wrong guess would create a wrongly named column
  # without any error.
  module Inflector
    # Singulars whose plural is not regular: the last word of a name, or the end of one for the first
    # four (`salesman`, `grandchild`). A regular word caught by mistake (`human`) only has to say `to:`.
    IRREGULAR = /((person|child|man)|(^|_)(mouse|goose|foot|tooth|ox|quiz|leaf|knife|life|wife|shelf|half|wolf|calf|loaf|thief|elf|self|scarf|hoof|datum|data|medium|media|criterion|analysis|index|matrix|vertex|appendix|status|sheep|fish|series|species|news|lens|epoch|stomach|monarch))$/
    # Plurals whose singular is not the word without its `s`.
    IRREGULAR_PLURAL = /(indices|matrices|vertices|appendices|axes|news|lens|atlas|canvas|series|species)$/

    # `:user` becomes `:users`.
    macro pluralize(word)
      {% unless word.is_a?(SymbolLiteral) %}
        {% word.raise "the table of a reference is derived from a literal Symbol, not from #{word}: name it with to:" %}
      {% end %}
      {% singular = word.id.stringify %}
      {% if singular =~ /_id$/ %}
        {% word.raise "#{word} already ends in _id: write the name without it (:#{singular[0...-3].id}), or name the table with to:" %}
      {% elsif singular =~ ::CQL::Inflector::IRREGULAR || singular =~ /(us|is|fe|[^aeiou]o)$/ %}
        {% word.raise "the plural of #{word} is not regular: name the table with to:" %}
      {% elsif singular =~ /[^s]s$/ %}
        {% word.raise "#{word} looks like a plural: write the singular (references :user), or name the table with to:" %}
      {% elsif singular =~ /[^aeiou]y$/ %}
        {{ (singular[0...-1] + "ies").id.symbolize }}
      {% elsif singular =~ /(s|x|z|ch|sh)$/ %}
        {{ (singular + "es").id.symbolize }}
      {% else %}
        {{ (singular + "s").id.symbolize }}
      {% end %}
    end

    # `:user` becomes `:user_id`.
    macro foreign_key(word)
      {% unless word.is_a?(SymbolLiteral) %}
        {% word.raise "the column of a reference is derived from a literal Symbol, not from #{word}: name it with column:" %}
      {% end %}
      {% if word.id.stringify =~ /_id$/ %}
        {% word.raise "#{word} already ends in _id: write the name without it, or name the column with column:" %}
      {% end %}
      {{ (word.id.stringify + "_id").id.symbolize }}
    end

    # `:commentable` becomes `:commentable_type`: the column that names the table a polymorphic reference points at.
    macro type_key(word)
      {% unless word.is_a?(SymbolLiteral) %}
        {% word.raise "the columns of a polymorphic reference are derived from a literal Symbol, not from #{word}" %}
      {% end %}
      {{ (word.id.stringify + "_type").id.symbolize }}
    end

    # The call `references`, `add_reference` and `remove_reference` expand to: *verb* with the derived
    # column and table, or *polymorphic_verb* with the `_id` and `_type` columns.
    macro reference(verb, polymorphic_verb, name, *, to, column, polymorphic, **options)
      {% unless polymorphic.is_a?(BoolLiteral) %}
        {% polymorphic.raise "polymorphic: takes true or false written out, not #{polymorphic}" %}
      {% end %}
      {% if polymorphic %}
        {% if to || column %}
          {% name.raise "a polymorphic reference points at any table and names its columns #{name.id}_id and #{name.id}_type: leave out to: and column:" %}
        {% end %}
        {% for option in %w[on_delete on_update deferrable] %}
          {% unless options[option].is_a?(NilLiteral) %}
            {% name.raise "a polymorphic reference has no foreign key (it points at any table): leave out #{option.id}:" %}
          {% end %}
        {% end %}
        {{ polymorphic_verb }}(
          ::CQL::Inflector.foreign_key({{ name }}), ::CQL::Inflector.type_key({{ name }}),
          {{ options.double_splat }}
        )
      {% else %}
        {{ verb }}(
          {% if column %}{{ column }}{% else %}::CQL::Inflector.foreign_key({{ name }}){% end %},
          references: {% if to %}{{ to }}{% else %}::CQL::Inflector.pluralize({{ name }}){% end %},
          {{ options.double_splat }}
        )
      {% end %}
    end

    # `:users` becomes `:user_id`. Only a plural with one possible singular is taken: `cases` could be
    # `cas` or `case`, `movies` could be `movy` or `movie`.
    macro join_key(table)
      {% unless table.is_a?(SymbolLiteral) %}
        {% table.raise "create_join_table takes literal table names, not #{table}: name the columns with columns:" %}
      {% end %}
      {% plural = table.id.stringify %}
      {% if plural =~ ::CQL::Inflector::IRREGULAR_PLURAL %}
        {% table.raise "the singular of #{table} is not certain: name the columns with columns: {:first_id, :second_id}" %}
      {% elsif plural =~ /(x|ss|sh)es$/ %}
        {{ (plural[0...-2] + "_id").id.symbolize }}
      {% elsif plural =~ /(ses|zes|ches|ies|ves|us|is|ss|oes)$/ || !(plural =~ /s$/) || plural[0...-1] =~ ::CQL::Inflector::IRREGULAR %}
        {% table.raise "the singular of #{table} is not certain: name the columns with columns: {:first_id, :second_id}" %}
      {% else %}
        {{ (plural[0...-1] + "_id").id.symbolize }}
      {% end %}
    end

    # `:tags, :posts` becomes `:posts_tags`: the two names in alphabetical order.
    macro join_table(first, second)
      {% unless first.is_a?(SymbolLiteral) && second.is_a?(SymbolLiteral) %}
        {% first.raise "create_join_table takes two literal table names: pass table_name: and columns: for anything else" %}
      {% end %}
      {{ [first.id.stringify, second.id.stringify].sort.join("_").id.symbolize }}
    end
  end
end
