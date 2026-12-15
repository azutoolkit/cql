module CQL
  module ActiveRecord
    # :nodoc:
    # Refuses, at compile time, a block that sets up a struct record: the block gets a copy, so what it sets is lost.
    module BlockRecord
      def self.check!(model : M.class) : Nil forall M
        {% if M < ::Struct %}
          {% raise "CQL: #{M} is a struct, so a block would set up a copy of the record and its changes would be lost. Pass the values as arguments instead, or make #{M} a class." %}
        {% end %}
      end
    end
  end
end
