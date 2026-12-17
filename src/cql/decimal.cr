require "big"
require "../cql"

# Exact decimal values for models: `require "cql/decimal"` after `require "cql"`.
#
# A decimal column (`Table#decimal`) is then read into a `BigDecimal` property and written from one,
# on every driver. It needs libgmp, which `big` links against; nothing else in CQL does.
#
# ```
# require "cql"
# require "cql/decimal"
#
# class Product
#   include CQL::ActiveRecord::Model(Int64)
#   db_context Shop, :products
#
#   property price : BigDecimal
#   property discount : BigDecimal?
# end
# ```
module CQL::Decimal
  # What a driver hands back for a decimal column, as a `BigDecimal`: text (the native PostgreSQL
  # engine's `DecimalText`, `PG::Numeric`, a SQLite text value), or the number SQLite stored.
  def self.read(value) : BigDecimal?
    case value
    when Nil        then nil
    when BigDecimal then value
    when Int        then BigDecimal.new(value)
    else                 BigDecimal.new(value.to_s)
    end
  rescue ex : InvalidBigDecimalException
    raise CQL::Error.new("Cannot read #{value.to_s.inspect} (#{value.class}) as a decimal: #{ex.message}")
  end

  # *value* as the plain decimal text a statement binds: no exponent, no trailing zeros after the
  # point, so equal decimals give equal text (`1.50` and `1.5` are both `"1.5"`).
  def self.text(value : BigDecimal) : String
    digits = value.value.abs.to_s
    scale = value.scale.to_i
    digits = digits.rjust(scale + 1, '0')
    whole, fraction = digits[0, digits.size - scale], digits[digits.size - scale, scale].rstrip('0')
    "#{"-" if value.value < 0}#{whole}#{"." unless fraction.empty?}#{fraction}"
  end

  # Whether a 64-bit float hands *text*, a decimal number, back as written: true for up to 15
  # significant digits in a float's range, and for the longer texts that are a float's own shortest
  # form (what a driver that reads a float gives back).
  def self.float_exact?(text : String) : Bool
    float = text.to_f64? || return false
    float.finite? && BigDecimal.new(float.to_s) == BigDecimal.new(text)
  end
end

abstract class DB::ResultSet
  # Reads the next column as an exact decimal.
  def read(type : BigDecimal.class) : BigDecimal
    index = next_column_index
    CQL::Decimal.read(read) || raise DB::ColumnTypeMismatchError.new(
      context: "#{self.class}#read", column_index: index, column_name: column_name(index),
      column_type: "Nil", expected_type: "BigDecimal")
  end

  # :ditto:
  def read(type : BigDecimal?.class) : BigDecimal?
    CQL::Decimal.read(read)
  end
end

abstract class Expression::BaseDialect
  # What a model's `BigDecimal` is bound as: its plain text.
  def decimal_parameter(value : BigDecimal) : DB::Any
    CQL::Decimal.text(value)
  end

  # `decimal_parameter`, checked before an insert or an update: a dialect whose database or driver
  # would not hand the value back as written refuses it.
  def bind_decimal(value : BigDecimal) : DB::Any
    decimal_parameter(value)
  end
end

class Expression::SqliteDialect
  # SQLite keeps a number in a NUMERIC column as a 64-bit integer or float, so that is what is bound:
  # the whole number, or the float that prints back as the decimal. Nothing is left to SQLite's own
  # reading of text. A decimal that is neither stays text (and `bind_decimal` refuses it).
  def decimal_parameter(value : BigDecimal) : DB::Any
    text = CQL::Decimal.text(value)
    text.to_i64? || (CQL::Decimal.float_exact?(text) ? text.to_f64 : text)
  end

  # Anything but a whole number that fits 64 bits or a value a 64-bit float hands back as written
  # (15 significant digits, or a float's own shortest form) would be rounded without a word: refused.
  def bind_decimal(value : BigDecimal) : DB::Any
    parameter = decimal_parameter(value)
    return parameter unless parameter.is_a?(String)
    raise CQL::SQLiteUnsupportedFeatureError.new("a decimal that neither a 64-bit integer nor a 64-bit float holds exactly (#{parameter})",
      "SQLite would round it; keep such values in a text column, or use PostgreSQL")
  end
end

class Expression::MySqlDialect
  # MySQL stores a DECIMAL exactly, but the `mysql` shard hands it over as a `Float64`. A value that
  # would not read back as written (more than 15 significant digits, unless they are a float's own
  # shortest form) is refused.
  def bind_decimal(value : BigDecimal) : DB::Any
    text = CQL::Decimal.text(value)
    return text if CQL::Decimal.float_exact?(text)
    raise CQL::MySqlUnsupportedFeatureError.new("a decimal a 64-bit float does not hand back as written (#{text})",
      "the mysql shard reads DECIMAL as Float64 and would round it; select it with CAST(... AS CHAR), or use PostgreSQL")
  end
end

class CQL::AlterTable
  # `add_column :price, BigDecimal, precision: 10, scale: 2`: the same as naming `CQL::Decimal`.
  def add_column(name : Symbol, type : BigDecimal.class, **options)
    add_column(name, CQL::Decimal, **options)
  end

  # :ditto:
  def remove_column(name : Symbol, type : BigDecimal.class, **options)
    remove_column(name, CQL::Decimal, **options)
  end
end
