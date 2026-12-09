require "./spec_helper"

private class DriftProbe
  include CQL::ActiveRecord::Model(Int32)
  db_context schema: UserDB, table: :users
  property name : String = ""
end

# Public methods `QueryBuilder(T)` defines in its own file, and the public class methods of a model.
private RELATION_METHODS = {{ CQL::ActiveRecord::Queryable::QueryBuilder.methods
                                .select { |method| method.visibility == :public && method.filename.ends_with?("active_record/query_builder.cr") }
                                .map(&.name.stringify).uniq.sort }}
private MODEL_CLASS_METHODS = {{ DriftProbe.class.methods.select { |method| method.visibility == :public }.map(&.name.stringify).uniq.sort }}

# Relation methods that are not meant to be called on the model class.
private RELATION_ONLY = %w[count_query merge model_class rebind to_a to_sql to_sql_with_params using with_query]

# Relation methods a model class should offer and does not yet: `User.joins(:posts)` needs `User.query.joins(:posts)`.
# `distinct_values` is here under another name: the class has `distinct(column, as:)`. Names only are compared, so a
# missing overload passes, and so does a method added to the relation from another file.
# Shrink this list as the class methods are generated from the relation; never grow it.
private KNOWN_DRIFT = %w[distinct_values get joins left_joins order_by where_gt where_lt where_primary_key]

describe "model class methods and QueryBuilder" do
  it "offers every relation method on the model class, but for the drift already known" do
    (RELATION_METHODS - MODEL_CLASS_METHODS - RELATION_ONLY).should eq KNOWN_DRIFT
  end

  it "lists as relation-only or drifted only methods the relation still has" do
    ((RELATION_ONLY + KNOWN_DRIFT) - RELATION_METHODS).should be_empty
  end
end
