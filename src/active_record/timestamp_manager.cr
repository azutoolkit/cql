module CQL
  module ActiveRecord
    # Module for managing timestamp fields (created_at, updated_at)
    # Provides automatic timestamp handling following Active Record conventions
    #
    # **Features**:
    # - Automatic created_at setting on record creation
    # - Automatic updated_at setting on record modification
    # - Touch functionality for updating timestamps without callbacks
    # - Bulk timestamp updates for multiple records
    #
    # **Example** Using timestamp management (the `users` table has `created_at`/`updated_at` columns)
    #
    # ```
    # user = User.new("Alice", "alice@example.com")
    # user.save  # Automatically sets created_at and updated_at
    # user.touch # Updates updated_at without running callbacks
    # ```
    module TimestampManager
      # Check if the model has a timestamp column
      # - **@param** column_name [Symbol] The timestamp column name
      # - **@return** [CQL::BaseColumn?] The column, or nil if the table has none by that name
      #
      # **Example** Checking for timestamp column
      #
      # ```
      # has_timestamp_column?(:created_at) # the column, or nil
      # ```
      macro has_timestamp_column?(column_name)
        {{@type.id}}.schema.fetch_table({{@type.id}}.table, model: {{@type.id}}.name).columns[{{column_name}}]?
      end

      # Automatically set timestamp fields before save
      # Sets created_at on create and updated_at on both create and update
      # - **@param** is_new_record [Bool] Whether this is a new record
      # - **@return** [Hash(Symbol, DB::Any)] Hash of timestamp attributes to update
      #
      # **Example** Setting timestamps
      #
      # ```
      # timestamp_attrs = prepare_timestamps(new_record?)
      # ```
      macro prepare_timestamps(is_new_record)
        current_time = Time.utc
        table = {{@type.id}}.schema.fetch_table({{@type.id}}.table, model: {{@type.id}}.name)
        has_created_at = table.columns[:created_at]?
        has_updated_at = table.columns[:updated_at]?

        timestamp_attrs = {} of Symbol => DB::Any

        if {{is_new_record}} && has_created_at
          timestamp_attrs[:created_at] = current_time.as(DB::Any)
        end

        if has_updated_at
          timestamp_attrs[:updated_at] = current_time.as(DB::Any)
        end

        timestamp_attrs
      end

      # Apply timestamp attributes to the record
      # - **@param** attrs [Hash(Symbol, DB::Any)] Timestamp attributes to apply
      #
      # **Example** Applying timestamps
      #
      # ```
      # apply_timestamps(timestamp_attrs)
      # ```
      macro apply_timestamps(attrs)
        unless {{attrs}}.empty?
          self.attributes({{attrs}}) if self.responds_to?(:attributes)
        end
      end

      # Validate that timestamp columns exist in the table
      # - **@param** fields [Array(Symbol)] Field names to validate
      # - **@raise** [CQL::Error] If any field doesn't exist in the table
      #
      # **Example** Validating timestamp fields
      #
      # ```
      # validate_timestamp_columns([:created_at, :updated_at])
      # ```
      macro validate_timestamp_columns(fields)
        table = {{@type.id}}.schema.fetch_table({{@type.id}}.table, model: {{@type.id}}.name)
        {{fields}}.each do |field_name|
          column = table.columns[field_name]?
          unless column
            raise table.unknown_column(field_name)
          end
        end
      end
    end
  end
end
