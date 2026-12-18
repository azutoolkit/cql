GeneratedSchema = CQL::Schema.define(
  :generated_schema,
  adapter: CQL::Adapter::SQLite,
  uri: ENV.fetch("DATABASE_URL", "sqlite3://examples/migration_example.db")) do
  table :cql_schema_migrations do
    primary :id, Int64
    text :name
    bigint :version, unique: true
    text :created_at, null: true
    text :updated_at, null: true
  end
end
