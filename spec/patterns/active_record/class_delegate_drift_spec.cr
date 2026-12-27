require "./spec_helper"

private class DriftProbe
  include CQL::ActiveRecord::Model(Int32)
  db_context schema: UserDB, table: :users
  property name : String = ""
end

# Public methods `QueryBuilder(T)` defines in its own file, `where_chain.cr`, `finder_methods.cr`, `calculations.cr`, `relation_sql.cr` or `SqlMethods`, but those
# deprecated there, and the public class methods of a model. A name with a deprecated overload and a current one (`order`) is kept.
private RELATION_METHODS = {{ CQL::ActiveRecord::Queryable::QueryBuilder.methods
                                .select { |method| method.visibility == :public && (method.filename.ends_with?("active_record/query_builder.cr") || method.filename.ends_with?("active_record/where_chain.cr") || method.filename.ends_with?("active_record/finder_methods.cr") || method.filename.ends_with?("active_record/calculations.cr") || method.filename.ends_with?("active_record/relation_sql.cr")) && !method.annotation(Deprecated) }
                                .map(&.name.stringify)
                                .+(CQL::ActiveRecord::Queryable::SqlMethods.methods
                                  .select { |method| method.visibility == :public && !method.annotation(Deprecated) }
                                  .map(&.name.stringify))
                                .uniq.sort }}
private MODEL_CLASS_METHODS = {{ DriftProbe.class.methods.select { |method| method.visibility == :public }.map(&.name.stringify).uniq.sort }}

# Relation methods that are not meant to be called on the model class (`_inject_loaded` and `_strict_reads=` are internal to
# preloading and strict loading, `_key_tuples` to the uniqueness rule;
# `get` reads a scalar after a `select`; a relation's loaded records are kept on the relation, so `load`, `loaded?`,
# `reload` and `includes?` need one).
private RELATION_ONLY = %w[_inject_loaded _key_tuples _strict_reads= and count_query get grouped_average grouped_count grouped_maximum grouped_minimum grouped_sum includes? load loaded? merge model_class or readonly? rebind reload source_query strict_loading? to_a to_sql to_sql_with_params using with_query]

# Relation methods whose block is evaluated in a scope of their own (`with <scope> yield`). A forward
# written as a plain `yield` (as `method_missing` makes) loses that scope, so each needs a hand-written forward.
private TYPED_BLOCK_METHODS = {{ CQL::ActiveRecord::Queryable::QueryBuilder.methods
                                   .select { |method| method.visibility == :public && method.accepts_block? && method.body.stringify =~ /with\s+\S+\s+yield/ }
                                   .map(&.name.stringify).uniq.sort }}
private CLASS_BLOCK_METHODS = {{ DriftProbe.class.methods.select { |method| method.visibility == :public && method.accepts_block? }.map(&.name.stringify).uniq.sort }}
private BOUND_BLOCK_METHODS = {{ CQL::ActiveRecord::BoundModel.methods.select { |method| method.visibility == :public && method.accepts_block? }.map(&.name.stringify).uniq.sort }}

# Names only are compared, so a missing overload passes, and so does a method added to the relation from another file.
describe "model class methods and QueryBuilder" do
  it "offers every relation method on the model class" do
    (RELATION_METHODS - MODEL_CLASS_METHODS - RELATION_ONLY).should be_empty
  end

  it "lists as relation-only only methods the relation still has" do
    (RELATION_ONLY - RELATION_METHODS).should be_empty
  end

  it "forwards every typed-block relation method from the class and the bound model" do
    TYPED_BLOCK_METHODS.should eq %w[having joins left_joins pick pluck pluck_async where]
    (TYPED_BLOCK_METHODS - CLASS_BLOCK_METHODS).should be_empty
    (TYPED_BLOCK_METHODS - BOUND_BLOCK_METHODS).should be_empty
  end
end
