module CQL
  # Makes the ids of models with a `String` key: 26 characters of Crockford's Base32, 48 bits of the time in
  # milliseconds and 80 random bits (https://github.com/ulid/spec).
  #
  # The ids of one process sort in the order they were made, also within a millisecond and when the clock goes back.
  # Those of several processes sort by the millisecond.
  module ULIDCompat
    ENCODING    = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    LENGTH      = 26
    RANDOM_BITS = 80

    @@lock = CQL::Compat::Mutex.new
    @@latest = 0_u128

    # A new id, for a record made at *time*. In the millisecond of the id before, or an earlier one, it is that id plus one.
    def self.generate(time : Time = Time.utc) : String
      encode(following(at(time)))
    end

    private def self.at(time : Time) : UInt128
      random = Random::Secure.rand(UInt128) >> (128 - RANDOM_BITS)
      (time.to_unix_ms.to_u128 << RANDOM_BITS) | random
    end

    private def self.following(id : UInt128) : UInt128
      @@lock.synchronize do
        id = @@latest + 1 if id >> RANDOM_BITS <= @@latest >> RANDOM_BITS
        @@latest = id
      end
    end

    private def self.encode(id : UInt128) : String
      String.build(LENGTH) do |text|
        (LENGTH - 1).downto(0) { |place| text << ENCODING[(id >> (5 * place)) & 31] }
      end
    end
  end
end
