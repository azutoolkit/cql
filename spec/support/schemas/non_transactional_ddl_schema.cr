# MySQL's dialect without its session lock: SQLite, which these schemas run on, has no GET_LOCK.
class UnlockedMySqlDialect < ::Expression::MySqlDialect
  def session_lock_sql : String?
    nil
  end
end

# SQLite underneath, but reports MySQL's dialect, so DDL is treated as non-transactional.
class NonTransactionalDdlSchema < CQL::Schema
  DIALECT = UnlockedMySqlDialect.new

  def dialect
    DIALECT
  end
end
