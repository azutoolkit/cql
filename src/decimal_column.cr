require "./column"

module CQL
  # The type to name for an exact decimal column where a Crystal type is asked for:
  # `add_column :price, CQL::Decimal, precision: 10, scale: 2`. In a table block it is `decimal`.
  # Models read such a column as `BigDecimal` once `require "cql/decimal"` is loaded.
  module Decimal
  end

  # An exact decimal column (`Table#decimal`): `NUMERIC(precision, scale)`, `DECIMAL` on MySQL. To the
  # query builder its values are decimal text (`"19.99"`), which every database reads as a number.
  # (Generic like `DateColumn`, and always `DecimalColumn(String)`.)
  class DecimalColumn(Type) < Column(Type)
    # The digits kept after the decimal point.
    getter scale : Int32? = nil

    # :nodoc:
    def decimal(precision : Int32?, scale : Int32?) : self
      raise ArgumentError.new("precision: must be 1 or more for the decimal #{@name}, got #{precision}") if precision && precision < 1
      raise ArgumentError.new("scale: needs precision: for the decimal #{@name}") if scale && !precision
      if precision && scale && !(0..precision).includes?(scale)
        raise ArgumentError.new("scale: must be between 0 and precision (#{precision}) for the decimal #{@name}, got #{scale}")
      end
      @precision, @scale = precision, scale
      self
    end

    # :nodoc:
    def precision=(digits : Int32?) : Nil
      decimal(digits, @scale)
    end

    # :nodoc:
    def collation=(name : (String | Symbol)?) : Nil
      raise ArgumentError.new("collation: applies to String columns, and #{@name} is a decimal") if name
    end

    def copy_to(table : Table) : BaseColumn
      DecimalColumn(String).new(@name, nil, @null).decimal(@precision, @scale).tap(&.table=(table))
    end

    # A model holds a decimal as `BigDecimal` (`require "cql/decimal"`), not as the text it is bound as.
    def model_type : String
      "BigDecimal"
    end

    protected def element_type : String
      @table.not_nil!.schema.adapter.dialect.decimal_type(@precision, @scale)
    end
  end
end
