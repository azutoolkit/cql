module CQL
  # Renders a statement builder to `{sql, params}` for the schema's dialect and binding.
  module Renderable
    # The SQL text and its bound parameters, rendered for the schema's dialect
    # (or by the given generator).
    def to_sql(gen : Expression::Generator? = nil)
      render(build, gen)
    end

    # Renders an already built statement to SQL and bound values.
    protected def render(statement : Expression::Node, gen : Expression::Generator? = nil)
      generator = gen || schema.new_generator
      generator.reset
      generator.binding = schema.binding
      statement.accept(generator)
      {generator.query, generator.params}
    end
  end
end
