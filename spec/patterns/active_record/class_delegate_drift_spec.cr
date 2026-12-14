require "./spec_helper"

private class DriftProbe
  include CQL::ActiveRecord::Model(Int32)
  db_context schema: UserDB, table: :users
  property name : String = ""
end

# Public methods `QueryBuilder(T)` defines in its own file, but those deprecated there, and the public class methods
# of a model. A name with a deprecated overload and a current one (`order`) is kept.
private RELATION_METHODS = {{ CQL::ActiveRecord::Queryable::QueryBuilder.methods
                                .select { |method| method.visibility == :public && method.filename.ends_with?("active_record/query_builder.cr") && !method.annotation(Deprecated) }
                                .map(&.name.stringify).uniq.sort }}
private MODEL_CLASS_METHODS = {{ DriftProbe.class.methods.select { |method| method.visibility == :public }.map(&.name.stringify).uniq.sort }}

# Relation methods that are not meant to be called on the model class (`get` reads a scalar after a `select`).
private RELATION_ONLY = %w[count_query get merge model_class rebind to_a to_sql to_sql_with_params using with_query]

# Names only are compared, so a missing overload passes, and so does a method added to the relation from another file.
describe "model class methods and QueryBuilder" do
  it "offers every relation method on the model class" do
    (RELATION_METHODS - MODEL_CLASS_METHODS - RELATION_ONLY).should be_empty
  end

  it "lists as relation-only only methods the relation still has" do
    (RELATION_ONLY - RELATION_METHODS).should be_empty
  end
end
