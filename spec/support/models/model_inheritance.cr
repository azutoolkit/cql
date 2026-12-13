# The parent model of `spec/patterns/active_record/model_inheritance_spec.cr`, in a file of its own so
# the spec can declare a file-private subclass of a model defined elsewhere.

InheritanceDB = CQL::Schema.define(:model_inheritance, adapter: CQL::Adapter::SQLite, uri: spec_sqlite_uri("model_inheritance.db")) do
  table :inheritance_people do
    primary :id, Int64
    text :name
  end

  table :inheritance_notes do
    primary :id, Int64
    bigint :person_id, null: true
    text :body
  end
end

module InheritanceLog
  class_getter calls = [] of String
end

class InheritanceNameValidator < CQL::ActiveRecord::Validations::CustomValidator
  def initialize(@record : InheritancePerson)
  end

  def valid? : Array(CQL::ActiveRecord::Validations::Error)
    return [] of CQL::ActiveRecord::Validations::Error unless @record.name == "forbidden"
    [CQL::ActiveRecord::Validations::Error.new(:name, "name is forbidden for staff")]
  end
end

class InheritanceReservedNameValidator < CQL::ActiveRecord::Validations::CustomValidator
  def initialize(@record : InheritancePerson)
  end

  def valid? : Array(CQL::ActiveRecord::Validations::Error)
    return [] of CQL::ActiveRecord::Validations::Error unless @record.name == "root"
    [CQL::ActiveRecord::Validations::Error.new(:name, "name is reserved")]
  end
end

class InheritanceNote
  include CQL::ActiveRecord::Model(Int64)
  db_context InheritanceDB, :inheritance_notes

  property person_id : Int64? = nil
  property body : String = ""

  def initialize(@person_id : Int64?, @body : String)
  end
end

class InheritancePerson
  include CQL::ActiveRecord::Model(Int64)
  db_context InheritanceDB, :inheritance_people

  property name : String = ""

  before_save :log_person
  after_destroy :log_person_destroyed
  validate :name, presence: true
  use InheritanceReservedNameValidator

  # A hook of the model's own: CQL's `inherited` hooks still run beside it.
  macro inherited
    INHERITED_HOOK_RAN = true
  end

  def initialize(@name : String = "")
  end

  private def log_person
    InheritanceLog.calls << "person"
  end

  private def log_person_destroyed
    InheritanceLog.calls << "person destroyed"
  end
end
