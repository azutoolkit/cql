module CQL
  # Logs through `CQL.config.logger` as it is when the line is written, so a logger configured
  # after CQL is loaded (or after `CQL.reset_config!`) receives it.
  module ConfiguredLog
    {% for level in %w[trace debug info notice warn error fatal] %}
      def self.{{level.id}}(*, exception : Exception? = nil, &)
        CQL.config.logger.{{level.id}}(exception: exception) { |emitter| yield emitter }
      end
    {% end %}
  end
end
