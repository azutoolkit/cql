module CQL::ActiveRecord
  # Single-table inheritance: subclasses of a model that says `single_table_inheritance` share its table, and a column of
  # that table names each row's class.
  #
  # ```
  # class Animal
  #   include CQL::ActiveRecord::Model(Int64)
  #   db_context AppDB, :animals
  #
  #   property name : String = ""
  #   property type : String?
  #   single_table_inheritance # the class in `type`
  # end
  #
  # class Dog < Animal
  # end
  #
  # Dog.create!(name: "rex") # type = "Dog"
  # Animal.all               # each row as its class: [#<Dog name: "rex">]
  # Dog.all                  # WHERE animals.type IN ('Dog', <Dog's subclasses>)
  # ```
  #
  # A subclass writes its `sti_name` (its class name; override `self.sti_name` to store another) into the column when
  # it is created; the base model leaves it as it is (nil reads as the base model). Reading a row whose name no
  # class answers to raises `CQL::SubclassNotFound`.
  module SingleTableInheritance
    # The select alias of the column a relation reads first to pick each row's class.
    MARKER = "cql_sti_type"

    macro included
      # The column naming each row's class, or nil for a model without single-table inheritance.
      def self.inheritance_column : Symbol?
        nil
      end

      # The value of `inheritance_column` for this class's records.
      def self.sti_name : String
        name
      end

      # The names whose rows this model reads, or nil to read every row.
      def self.cql_sti_names : Array(String)?
        nil
      end

      # :nodoc:
      # The condition limiting a statement to this model's rows (`type IN (...)`), or nil when it reads every row.
      def self.cql_sti_condition : ::Expression::ConditionBuilder?
        return unless (names = cql_sti_names) && (column = inheritance_column)
        ::Expression::Column.new(cql_column(column)).in(names.map(&.as(DB::Any)))
      end

      # :nodoc:
      # Sets the inheritance column in *attrs* to this subclass's `sti_name` when *attrs* leave it unset or nil.
      def self.cql_stamp_inheritance(attrs : Hash(Symbol, DB::Any)) : Nil
        return unless (column = inheritance_column) && cql_sti_names
        attrs[column] = sti_name if attrs[column]?.nil?
      end

      # :nodoc:
      # *statement* (a `CQL::Delete` or `CQL::Update`) limited to this model's rows.
      def self.cql_sti_scoped(statement : S) : S forall S
        if condition = cql_sti_condition
          statement.where { condition }
        else
          statement
        end
      end

      # :nodoc:
      def cql_stamp_inheritance! : Nil
      end
    end

    # Stores each record's class in *column* (a nilable `String` property of the model): see `SingleTableInheritance`.
    macro single_table_inheritance(column = :type)
      def self.inheritance_column : Symbol?
        {{ column }}
      end

      # :nodoc:
      # Builds the record of a row whose `inheritance_column` is *value* from *rs*: as this model for nil, "" or its own
      # name, else as the subclass whose `sti_name` it is. Each class is called by name: `new` through a class that
      # has subclasses would build that class's virtual type.
      def self.cql_sti_build(value : String?, rs : ::DB::ResultSet) : {{ @type }}
        return {{ @type }}.new(rs) if value.nil? || value.empty? || value == {{ @type }}.sti_name
        \{% for subclass in {{ @type }}.all_subclasses %}
          return \{{ subclass }}.new(rs) if value == \{{ subclass }}.sti_name
        \{% end %}
        raise CQL::SubclassNotFound.new({{ @type }}.name, {{ column }}, value)
      end

      def self.cql_sti_names : Array(String)?
        return nil if self == {{ @type }}
        \{% begin %}
          [sti_name, \{% for subclass in @type.all_subclasses %}\{{ subclass }}.sti_name, \{% end %}]
        \{% end %}
      end

      # A row a relation of this hierarchy reads starts with the class's name (`MARKER`): the record is built as that
      # class from the columns after it. Other result sets build this class.
      def self.new(rs : ::DB::ResultSet)
        index = rs.next_column_index
        unless index < rs.column_count && rs.column_name(index) == CQL::ActiveRecord::SingleTableInheritance::MARKER
          return previous_def
        end
        value = rs.read(String?)
        names = (rs.next_column_index...rs.column_count).map { |column| rs.column_name(column) }
        record = cql_sti_build(value, CQL::ActiveRecord::EagerLoading::SlicedResultSet.new(rs, rs.next_column_index, names))
        record.as?(self) || raise CQL::SubclassNotFound.new(name, {{ column }}, value.to_s, outside: true)
      end

      # :nodoc:
      def cql_stamp_inheritance! : Nil
        \{% unless @type.instance_vars.any? { |ivar| ivar.name == {{ column.id.stringify }} } %}
          \{% raise "CQL inheritance_column error in #{@type}: declare `property #{ {{ column.id.stringify }}.id } : String?`, the column naming each record's class." %}
        \{% end %}
        self.{{ column.id }} ||= self.class.sti_name unless self.class == {{ @type }}
      end
    end
  end
end
