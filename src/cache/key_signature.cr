module CQL
  module Cache
    # Text that identifies a list of values without ambiguity, for hashing into a cache key. Each value
    # is written with its type and length, so `["1,2"]` and `[1, 2]`, or `1` and `"1"`, never collide.
    module KeySignature
      def self.of(values : Enumerable) : String
        String.build { |io| values.each { |value| append(io, value) } }
      end

      def self.of(sql : String, params : Enumerable) : String
        String.build do |io|
          append(io, sql)
          params.each { |value| append(io, value) }
        end
      end

      # Pairs in key order, so the same parameters give the same signature however they were added.
      def self.of(params : Hash(String, _)) : String
        String.build do |io|
          params.to_a.sort_by!(&.[0]).each do |name, value|
            append(io, name)
            append(io, value)
          end
        end
      end

      private def self.append(io : IO, value) : Nil
        text = value.is_a?(Bytes) ? value.hexstring : value.to_s
        io << value.class.name << '#' << text.bytesize << ':' << text << ';'
      end
    end
  end
end
