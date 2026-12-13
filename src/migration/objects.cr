require "../database_objects"

module CQL
  abstract class BaseMigration
    include DatabaseObjects

    # Runs *action*, or, while `change` is recorded for a rollback, queues its inverse. The inverse is
    # written out first, so a change that has none, or that the database cannot do, raises before
    # anything runs.
    private def database_change(action : Expression::DatabaseAction) : Nil
      reversal = @reversal
      return schema.database_change(action) unless reversal
      # A change with nothing to undo (a refresh) leaves no step.
      undo = action.inverse || return
      sql = undo.accept(schema.new_generator)
      reversal.step { schema.exec(sql) }
    end
  end
end
