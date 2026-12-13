require "./quoted_name"

module CQL
  # :nodoc:
  abstract class BaseColumn
    include QuotedNameCache

    # What a collation may be called: PostgreSQL's ICU names carry hyphens (`en-US-x-icu`), and its
    # libc ones dots and at signs (`en_US.utf8`, `sr_RS@latin`). A hyphen stands between two name
    # characters: `--` would start a comment where the name is written bare.
    COLLATION_NAME = /\A[A-Za-z_][A-Za-z0-9_.@]*(?:-[A-Za-z0-9_.@]+)*\z/

    # The fractional digits a timestamp may keep.
    TIMESTAMP_PRECISION = 0..6

    # The collation the column sorts and compares by (`collation:`), nil for the database's own.
    getter collation : String? = nil
    # The comment kept with the column (`comment:`) where the database stores one.
    getter comment : String? = nil
    # The fractional seconds digits of a timestamp column (`precision:`), nil for the database's default.
    getter precision : Int32? = nil
    # Declared with `array: true`: an array of the column's type (PostgreSQL and CockroachDB).
    getter? array : Bool = false
    # Declared with `zone: true` or `timestamptz`: a timestamp kept with its time zone where the database has one.
    getter? zone : Bool = false

    # The expression a generated column is computed from (`generated:`), nil for a column that is written.
    getter generated : String? = nil
    # A generated column keeps its value in the row (`stored: true`) or computes it when read.
    getter? stored : Bool = true

    # :nodoc:
    def array=(@array : Bool) : Nil
    end

    # :nodoc:
    # Makes the column a generated one: the database computes it from *expression*, trusted SQL like a
    # check's condition.
    def generate(expression : String, stored : Bool = true) : Nil
      raise ArgumentError.new("generated: needs the expression #{name} is computed from, and got an empty one") if expression.blank?
      raise ArgumentError.new("#{name} takes default: or generated:, not both: the database computes a generated column") unless default.nil?
      @generated = expression.strip
      @stored = stored
    end

    # :nodoc:
    # The column, for a statement that writes it. A generated column is refused: the database computes it.
    def writable! : self
      generated.try do |expression|
        raise ArgumentError.new("#{name} is a generated column: the database computes it as #{expression}, so it is not written")
      end
      self
    end

    # :nodoc:
    abstract def collation=(name : (String | Symbol)?)
    # :nodoc:
    abstract def comment=(comment : String?)
    # :nodoc:
    abstract def precision=(digits : Int32?)

    # A copy of this column owned by *table* (used for CTEs and derived tables).
    abstract def copy_to(table : Table) : BaseColumn

    # Complete declaration copy used by explicit resource bindings.
    abstract def copy_declaration_to(table : Table) : BaseColumn

    # :nodoc:
    # A copy that allows or refuses NULL.
    abstract def with_null(null : Bool) : BaseColumn

    # :nodoc:
    # A copy with another default.
    abstract def with_default(default : DB::Any) : BaseColumn
  end
end
