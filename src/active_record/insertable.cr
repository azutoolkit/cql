module CQL
  module ActiveRecord
    # Insertable module provides create! methods for ActiveRecord models.
    #
    # ## UUID/ULID Generation in Transactions
    #
    # **Important Note:** UUIDs and ULIDs are generated client-side BEFORE the INSERT
    # statement is executed. This design ensures cross-database compatibility (SQLite,
    # PostgreSQL, MySQL) by storing these IDs as strings.
    #
    # **Transaction Behavior:**
    # - If a transaction rolls back after UUID/ULID generation, the generated ID is
    #   not reused. This is expected behavior and does not cause data integrity issues.
    # - The UUID/ULID address space is large enough (128 bits for UUID, 128 bits for
    #   ULID) that "wasted" IDs are statistically insignificant.
    # - For Int32/Int64 primary keys, the database handles ID generation via
    #   auto-increment, so rollbacks do not waste IDs at the application level.
    #
    # **Example with transactions** (for a model with a UUID key):
    # ```
    # User.transaction do |tx|
    #   User.create!(name: "Alice", email: "alice@example.com") # UUID generated here
    #   tx.rollback                                             # UUID is "wasted" but harmless
    # end
    # ```
    module Insertable
      macro included
        # Find a record by attributes or create it if not found, through the model's query (its default scope's
        # equality conditions are given to the new record). It is inserted as `create!` does, without
        # validations or callbacks. See `QueryBuilder#find_or_create_by`.
        # - **@param** attributes [NamedTuple] The attributes to match, and to create with
        #   (an overload takes a `Hash(Symbol, DB::Any)`)
        # - **@return** [{{@type.id}}] The found or created record
        #
        # **Example**
        #
        # ```
        # user = User.find_or_create_by(name: "Alice", email: "alice@example.com")
        # ```
        def self.find_or_create_by(**attributes) : self
          query.find_or_create_by(**attributes)
        end

        def self.find_or_create_by(attributes : Hash(Symbol, DB::Any)) : self
          query.find_or_create_by(attributes)
        end

        # Inserts *rows* with multi-row INSERT statements and returns the number inserted.
        # Runs no validations or callbacks. Fills missing `created_at`/`updated_at` columns and,
        # for UUID and ULID keys, missing ids. A *batch_size* may not bind more values per
        # statement than the dialect's `max_bind_params`.
        #
        # ```
        # User.insert_all([{name: "Ada", email: "ada@example.com"}, {name: "Linus", email: "linus@example.com"}])
        # ```
        def self.insert_all(rows : Array(Hash(Symbol, DB::Any)), batch_size : Int32? = nil) : Int64
          _bulk_insert(rows).call(batch_size)
        end

        def self.insert_all(rows : Array(NamedTuple), batch_size : Int32? = nil) : Int64
          insert_all(rows.map { |row| cql_bindings(row) }, batch_size)
        end

        # Like `insert_all`, but a row whose *on_conflict* columns match an existing row updates it:
        # the *update* columns take the incoming values (by default every inserted column except
        # the conflict columns, the primary key and `created_at`; `[] of Symbol` leaves the row as it is).
        # The *on_conflict* columns need a unique index or constraint.
        # Returns the rows affected as the database reports them (MySQL counts a changed row twice and
        # an unchanged one as zero).
        #
        # ```
        # User.upsert_all([{email: "ada@example.com", name: "Ada"}], on_conflict: :email, update: [:name])
        # ```
        def self.upsert_all(rows : Array(Hash(Symbol, DB::Any)), on_conflict : Symbol | Array(Symbol), update : Array(Symbol)? = nil, batch_size : Int32? = nil) : Int64
          target = on_conflict.is_a?(Symbol) ? [on_conflict] : on_conflict
          kept = inheritance_column.try { |column| [column] } || [] of Symbol
          _bulk_insert(rows, CQL::ActiveRecord::BulkInsert::Conflict.new(target, update, kept)).call(batch_size)
        end

        def self.upsert_all(rows : Array(NamedTuple), on_conflict : Symbol | Array(Symbol), update : Array(Symbol)? = nil, batch_size : Int32? = nil) : Int64
          upsert_all(rows.map { |row| cql_bindings(row) }, on_conflict, update, batch_size)
        end

        private def self._bulk_insert(rows : Array(Hash(Symbol, DB::Any)), conflict : CQL::ActiveRecord::BulkInsert::Conflict? = nil) : CQL::ActiveRecord::BulkInsert
          {% if Pk == UUID %}
            generate_id = -> { UUID.random.to_s.as(DB::Any) }
          {% elsif Pk == String %}
            generate_id = -> { CQL::ULIDCompat.generate.as(DB::Any) }
          {% else %}
            generate_id = nil
          {% end %}
          rows = rows.map { |row| row.dup.tap { |stamped| cql_stamp_inheritance(stamped) } } if cql_sti_names
          CQL::ActiveRecord::BulkInsert.new(self.schema, self.table, rows, generate_id, conflict, primary_key_columns.first, self.name)
        end

        # Create a new record with given attributes and return it as stored, with the values the
        # database filled in. A model that reads through CQL's own `self.query` gets the row from the
        # INSERT's RETURNING clause where the dialect `supports_returning?` (PostgreSQL, CockroachDB);
        # otherwise the row is read back by id through `self.query`.
        # - **@param** attrs [Hash(Symbol, DB::Any)] The attributes to use
        # - **@return** [{{@type.id}}] The created record instance
        #
        # **Example** Creating a new record
        #
        # ```
        # user = User.create!({:name => "Alice", :email => "alice@example.com"} of Symbol => DB::Any)
        # ```
        def self.create!(attrs : Hash(Symbol, DB::Any), context : CQL::ActiveRecord::BoundModel(self)? = nil) : self
          cql_on_shard(context ? nil : cql_shard_for(attrs)) do
            next _cql_insert_attributes(attrs, context) unless cql_writes_parents?
            inserted = nil.as(self?)
            (context || self).schema.atomically do
              inserted = _cql_insert_attributes(attrs, context).tap(&._cql_write_parents(1_i64))
            end
            inserted || raise CQL::Error.new("#{name}: the insert did not finish")
          end
        end

        # :nodoc:
        # The INSERT of `create!(attrs)`; `create!` writes its parents (counter caches, touches) in the same transaction.
        def self._cql_insert_attributes(attrs : Hash(Symbol, DB::Any), context : CQL::ActiveRecord::BoundModel(self)?) : self
          # The including model's, which a subclass shares
          model = context || self
          schema = model.schema
          table = self.table
          table_columns = schema.fetch_table(table, model: self.name).columns
          {% if Pk < Tuple %}
            # The key is the caller's: its columns are written as given
            insertable_attrs = attrs.select { |key, _| table_columns.has_key?(key) }
          {% else %}
            insertable_attrs = attrs.select { |key, _| key != primary_key_column && table_columns.has_key?(key) }
          {% end %}
          cql_stamp_inheritance(insertable_attrs)
          fill_secure_tokens(insertable_attrs)

          {% if Pk < Tuple %}
            missing = primary_key_columns.reject { |column| insertable_attrs.has_key?(column) }
            raise ArgumentError.new("#{name}.create! needs every primary key column, missing #{missing.join(", ")}") unless missing.empty?
            values = { {% for type, index in Pk.type_vars %} insertable_attrs[primary_key_columns[{{index}}]], {% end %} }
            key = begin
              id_from(values)
            rescue OverflowError
              nil
            end || raise ArgumentError.new("#{name}.create! key #{values} does not fit #{Pk}")
          {% elsif Pk == UUID %}
            # Stored as a String for SQLite compatibility
            generated_id = UUID.random
            insertable_attrs[primary_key_column] = generated_id.to_s.as(DB::Any)
          {% elsif Pk == String %}
            generated_id = CQL::ULIDCompat.generate
            insertable_attrs[primary_key_column] = generated_id.as(DB::Any)
          {% end %}

          insert = CQL::Insert.new(schema).into(table).values(insertable_attrs)
          return insert.back(table_columns.keys).get!(self).with_binding(context.try(&.binding)) if static_query? && schema.dialect.supports_returning?

          {% if Pk < Tuple %}
            insert.commit
            CQL::ActiveRecord::DefaultScope.skip { model.find!(key) }
          {% elsif Pk == UUID || Pk == String %}
            insert.commit
            CQL::ActiveRecord::DefaultScope.skip { model.find!(generated_id) }
          {% else %}
            # Int32/Int64 - use database auto-increment
            pk_id = insert.last_insert_id(as: Pk)

            {% if Pk == Int32 %}
              if pk_id > Int32::MAX || pk_id < Int32::MIN
                raise CQL::Error.new("Primary key overflow: #{pk_id} exceeds Int32 range")
              end
              CQL::ActiveRecord::DefaultScope.skip { model.find!(pk_id.to_i32) }
            {% else %}
              CQL::ActiveRecord::DefaultScope.skip { model.find!(pk_id.as(Pk)) }
            {% end %}
          {% end %}
        end

        # Create a new record with given fields (see `create!(attrs)`)
        # - **@param** fields [NamedTuple] The fields to use
        # - **@return** [{{@type.id}}] The created record instance
        #
        # **Example** Creating a new record
        #
        # ```
        # user = User.create!(name: "Alice", email: "alice@example.com")
        # ```
        def self.create!(**fields) : self
          CQL::ActiveRecord::ColumnCheck.keys!(self, fields, CQL::ActiveRecord::ColumnCheck::Inserted)
          create!(cql_bindings(fields))
        end

        # Insert a model instance, without validations or callbacks, and set its new id
        # - **@param** record [{{@type.id}}] The record to create
        # - **@return** [{{@type.id}}] The record, with its new id
        #
        # **Example** Creating a new record from a model instance
        #
        # ```
        # user = User.new(name: "Alice", email: "alice@example.com")
        # User.create!(user)
        # ```
        def self.create!(record : self) : self
          record.cql_on_record_shard do
            next _cql_insert_record(record) unless cql_writes_parents?
            inserted = nil.as(self?)
            record.persistence_schema.atomically do
              inserted = _cql_insert_record(record).tap(&._cql_write_parents(1_i64))
            end
            inserted || raise CQL::Error.new("#{name}: the insert did not finish")
          end
        end

        # :nodoc:
        # The INSERT of `create!(record)`; `create!` writes its parents (counter caches, touches) in the same transaction.
        def self._cql_insert_record(record : self) : self
          record.check_writable!("create")
          record.cql_normalize_attributes!
          record.fill_secure_tokens!
          undo_insert = record.persistence_snapshot
          record.cql_stamp_inheritance!
          schema = record.persistence_schema
          record.ensure_exact_decimals!
          attrs = record.writable_attributes
          {% unless Pk < Tuple %}
            attrs.delete(primary_key_column)
          {% end %}

          # Filter out ignored fields (fields not in the database schema)
          table = self.table
          table_columns = schema.fetch_table(table, model: self.name).columns.keys
          filtered_attrs = attrs.select { |key, _| table_columns.includes?(key) }

          {% if Pk < Tuple %}
            # The key's columns are the record's own properties, written with the others
            CQL::Insert
              .new(record.persistence_schema)
              .into(self.table)
              .values(filtered_attrs)
              .commit

            record.id = record.primary_key_value
          {% elsif Pk == UUID %}
            # Generate UUID before insert, store as String for SQLite compatibility
            generated_id = UUID.random
            filtered_attrs[primary_key_column] = generated_id.to_s.as(DB::Any)

            CQL::Insert
              .new(record.persistence_schema)
              .into(self.table)
              .values(filtered_attrs)
              .commit

            record.id = generated_id
          {% elsif Pk == String %}
            # Generate ULID before insert (ULID stored as String)
            generated_id = CQL::ULIDCompat.generate
            filtered_attrs[primary_key_column] = generated_id.as(DB::Any)

            CQL::Insert
              .new(record.persistence_schema)
              .into(self.table)
              .values(filtered_attrs)
              .commit

            record.id = generated_id
          {% else %}
            # Int32/Int64 - use database auto-increment
            id = CQL::Insert
              .new(record.persistence_schema)
              .into(self.table)
              .values(filtered_attrs)
              .last_insert_id(as: Pk)

            {% if Pk == Int32 %}
              if id > Int32::MAX || id < Int32::MIN
                raise CQL::Error.new("Primary key overflow: #{id} exceeds Int32 range")
              end
              record.id = id.to_i32
            {% else %}
              record.id = id.as(Pk)
            {% end %}
          {% end %}

          # A rollback deletes the row, so the record becomes unsaved again and a later `save!` inserts it
          schema.on_rollback(&undo_insert)
          record._cql_store_shard_key!
          record.as(self)
        end

        # :nodoc:
        # A proc that puts this record's id back as it is now.
        protected def persistence_snapshot : ->
          previous_id = _cql_key
          -> do
            if previous = previous_id
              self.id = previous
            else
              clear_id!
            end
            nil
          end
        end

        # Validate this record as `:create` and insert it, with its timestamps set as `save` sets them
        # (`set_timestamps!` comes from `Persistence`) and its `has_secure_token` attributes filled; no callbacks run.
        # - **@return** [{{@type.id}}] The record, with its new id
        # - **@raise** [CQL::RecordInvalid] If validation fails
        def create!
          set_timestamps!
          fill_secure_tokens!
          validate!(:create)

          saving_changes { self.id = self.class.create!(self)._cql_key! }
          self
        end
      end
    end
  end
end
