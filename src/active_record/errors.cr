require "json"

module CQL
  # The validation errors of a record, as `record.errors` returns them. `valid?`, `validate!` and `save` fill it;
  # `add` puts one in, so a validation callback or a validator can make the record invalid with a field error.
  #
  # It reads like the array it replaced (`each`, `map`, `first`, `size`, `empty?`, `[0]`, `== [...]`) and adds
  # lookups by field:
  #
  # ```
  # user.valid?         # => false
  # user.errors[:email] # => ["email must be present"]
  # user.errors.details # => {:email => [{error: :presence}]}
  # user.errors.add(:email, "email is already taken")
  # user.errors.to_json # => {"email":["email must be present","email is already taken"]}
  # ```
  class Errors
    include Enumerable(ActiveRecord::Validations::Error)

    alias Error = ActiveRecord::Validations::Error

    def initialize(errors : Array(Error) = [] of Error)
      @errors = errors.dup
    end

    def each(& : Error ->) : Nil
      @errors.each { |error| yield error }
    end

    # Adds an error on *field*. *type* names the rule for `details` and `added?` (`:invalid` when nil).
    def add(field : Symbol, message : String, type : Symbol? = nil) : Error
      error = Error.new(field, message, type)
      @errors << error
      error
    end

    def <<(error : Error) : self
      @errors << error
      self
    end

    def concat(errors : Enumerable(Error)) : self
      errors.each { |error| @errors << error }
      self
    end

    # Adds another record's errors, as a parent reporting a child's.
    def merge!(other : Errors) : self
      concat(other.to_a)
    end

    def +(other : Enumerable(Error)) : Errors
      Errors.new(@errors + other.to_a)
    end

    def [](index : Int) : Error
      @errors[index]
    end

    def []?(index : Int) : Error?
      @errors[index]?
    end

    def last : Error
      @errors.last
    end

    def last? : Error?
      @errors.last?
    end

    # The messages on *field*, in the order they were added.
    def [](field : Symbol) : Array(String)
      messages_for(field)
    end

    def messages_for(field : Symbol) : Array(String)
      @errors.compact_map { |error| error.message if error.field == field }
    end

    # Whether *field* has an error.
    def include?(field : Symbol) : Bool
      @errors.any?(&.field.==(field))
    end

    # The same question as `include?(field)`: `Enumerable#includes?` would compare errors with the symbol.
    def includes?(field : Symbol) : Bool
      include?(field)
    end

    # Whether *field* has an error of *type* (`:presence`, `:size`, ... or the type given to `add`).
    def added?(field : Symbol, type : Symbol) : Bool
      @errors.any? { |error| error.field == field && (error.type || :invalid) == type }
    end

    # Whether *field* has an error with *message*.
    def added?(field : Symbol, message : String) : Bool
      @errors.any? { |error| error.field == field && error.message == message }
    end

    # Removes *field*'s errors and returns them.
    def delete(field : Symbol) : Array(Error)
      removed, @errors = @errors.partition(&.field.==(field))
      removed
    end

    def clear : self
      @errors.clear
      self
    end

    def size : Int32
      @errors.size
    end

    def empty? : Bool
      @errors.empty?
    end

    def messages : Array(String)
      @errors.map(&.message)
    end

    # CQL's messages already name their field ("email must be present"), so these are `messages`.
    def full_messages : Array(String)
      messages
    end

    def attribute_names : Array(Symbol)
      @errors.map(&.field).uniq!
    end

    def group_by_attribute : Hash(Symbol, Array(Error))
      @errors.group_by(&.field)
    end

    # Each field's error types, `:invalid` for an error added without one.
    def details : Hash(Symbol, Array(NamedTuple(error: Symbol)))
      details = {} of Symbol => Array(NamedTuple(error: Symbol))
      @errors.each { |error| (details[error.field] ||= [] of NamedTuple(error: Symbol)) << {error: error.type || :invalid} }
      details
    end

    # Each field's messages.
    def to_h : Hash(Symbol, Array(String))
      hash = {} of Symbol => Array(String)
      @errors.each { |error| (hash[error.field] ||= [] of String) << error.message }
      hash
    end

    def to_a : Array(Error)
      @errors.dup
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        to_h.each { |field, messages| json.field(field.to_s) { messages.to_json(json) } }
      end
    end

    def ==(other : Errors) : Bool
      to_a == other.to_a
    end

    def ==(other : Array) : Bool
      @errors == other
    end

    # Consistent with `==`, so a struct record holding errors hashes by their content.
    def hash(hasher)
      @errors.hash(hasher)
    end

    def to_s(io : IO) : Nil
      io << "#<CQL::Errors " << messages.join(", ") << '>'
    end

    def inspect(io : IO) : Nil
      to_s(io)
    end
  end
end
