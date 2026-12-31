# crystal-db keeps one prepared statement per SQL text on each connection for as long as the connection lives. Texts do
# not run out: an `IN` list of another length is another text, and so is a savepoint, whose name is drawn at random. So
# a connection that crosses the limit lets go of its oldest statements the next time it leaves the pool, the one moment
# at which nothing can be reading from them. One that is still in use is prepared again and is then among the newest.
#
# CQL's own PostgreSQL driver has a cache of its own (`CQL::Postgres::StatementCache`) and keeps none here.
module CQL::StatementLimit
  # Statements a connection starts its next use with, at most.
  KEPT = 256
end

class DB::StringKeyCache(T)
  # :nodoc:
  # Removes the oldest values until *limit* are left, and yields each.
  def cql_shrink(limit : Int32, & : T ->) : Nil
    while @cache.size > limit
      yield @cache.shift[1]
    end
  end
end

abstract class DB::Connection
  protected def before_checkout
    previous_def
    @statements_cache.cql_shrink(CQL::StatementLimit::KEPT, &.close)
  end
end

# The `mysql` shard forgets a closed statement without telling the server, which keeps it, and counts it against
# `max_prepared_stmt_count`, until the connection ends. `finished`: the shard may be required after `cql`, or not at
# all. Checked against 0.16.0; a shard that closes its statements itself is left as it is.
macro finished
  {% if @top_level.has_constant?(:MySql) && MySql.has_constant?(:Statement) && MySql.has_constant?(:Connection) &&
          MySql::Connection.has_method?(:write_packet) && !MySql::Statement.methods.any?(&.name.== "do_close") %}
    class MySql::Statement
      protected def do_close
        super
        conn.write_packet do |packet|
          packet.write_byte 0x19u8 # COM_STMT_CLOSE; the server sends no answer
          packet.write_bytes @statement_id, IO::ByteFormat::LittleEndian
        end
      rescue
        # The connection (a plain or a TLS socket) is gone, and its statements with it. The next query on it finds that
        # out; an error raised here, as the connection leaves the pool, would cost the pool a place.
      end
    end
  {% end %}
end
