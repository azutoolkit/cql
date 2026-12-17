module CQL
  module ActiveRecord
    # Compile-time checks on the keyword arguments of query and write methods.
    module ColumnCheck
      # The keys of a filter (`where`, `find_by`): stored columns only.
      struct Stored; end

      # Stored columns of a statement on the model's table alone (`update_all`, `delete_by!`), where no joined table
      # can be named.
      struct Unjoined; end

      # The keys of an assignment (`create!`, `build`, `update!`): stored columns and the attributes the database
      # does not store but the model can be given (`@[DB::Field(ignore: true)]` with a setter, such as a password
      # confirmation).
      struct Assignable; end

      # The keys of a direct insert (the class `create!(**fields)`): as `Assignable`, except a `has_secure_password`
      # attribute. The insert writes columns only, so the password would be dropped without a word: naming one is an
      # error that says to set it on a record and save that instead.
      struct Inserted; end

      # Does nothing at run time. At compile time, raises when a key of *fields* is not a column of *model*: a stored
      # instance variable (under its `DB::Field` key when it has one) or `id`, plus, for `Assignable`, an ignored
      # instance variable that has a setter. A qualified key (`"posts.title"`) is left to the lookup at run time.
      # The Hash forms of the filters are not checked: they are the way to name a column the model does not map.
      #
      # ```
      # User.where(emial: "a") # Error: CQL: User has no column `emial`. Its columns: email, id, name ...
      # ```
      def self.keys!(model : M.class, fields : N, kind : K.class = Stored) : Nil forall M, N, K
        {%
          # `id` names the primary key whatever its column; writes never assign it, but taking it there is harmless
          columns = ["id"]
          unstored = [] of Nil
          M.instance_vars.each do |ivar|
            field = ivar.annotation(::DB::Field)
            name = ivar.name.stringify
            if CQL::ActiveRecord::TypedColumns::INTERNAL_GETTERS.includes?(name)
              # the record's own state, not an attribute
            elsif field && field[:ignore]
              columns << name if (K == Assignable || K == Inserted) && M.has_method?(name + "=")
              unstored << name if ivar.type.union_types.any? { |type| type.name == "CQL::ActiveRecord::SecurePassword::Plaintext" }
            elsif name != "cql_readonly"
              columns << (field && field[:key] ? field[:key].id.stringify : name)
            end
          end
          N.keys.each do |key|
            if K == Inserted && unstored.includes?(key.stringify)
              raise "CQL: #{M}.create!(**fields) inserts columns directly, without callbacks, so `#{key.id}`, which the database does not store, would be lost. Set it on a record and save that: `record.#{key.id} = ...` then `record.save!`."
            end
            unless key.stringify.includes?(".") || columns.includes?(key.stringify)
              hash_form = "the Hash form (`{:#{key.id} => value}`) for a column the model does not map."
              hint = (K == Assignable || K == Inserted) ? "Declare it as a property (one the database does not store: `@[DB::Field(ignore: true)]` with a setter)." : (K == Unjoined ? "Use " + hash_form : "Qualify a joined table's column (`\"posts.#{key.id}\":`), or use " + hash_form)
              raise "CQL: #{M} has no column `#{key.id}`. Its columns: #{columns.uniq.sort.join(", ").id}. #{hint.id}"
            end
          end
        %}
      end

      # Does nothing at run time. At compile time, raises when a key of *nested* (`joins(posts: :comments)`) is not an
      # association of *model*. The names below the keys are checked when the call runs.
      def self.associations!(model : M.class, nested : N) : Nil forall M, N
        {%
          # A model that has subclasses stands for itself and them here, and has no constants: its own class is
          # found among its superclass's subclasses. A subclass finds the enum on the ancestor that declares it.
          # (Two file-private classes of one name under one superclass would be confused; none is a CQL model.)
          model = M.superclass.subclasses.find { |type| type.stringify == M.stringify }
          raise "CQL: cannot find the class #{M} names among #{M.superclass}'s subclasses" unless model
          model = ([model] + model.ancestors).find(&.constant(:Association))
          members = model.constant(:Association).resolve.constants.map(&.stringify)
          N.keys.each do |key|
            unless members.includes?(key.stringify.camelcase)
              names = members.reject { |member| member == "CqlNone" }.map(&.underscore)
              raise "CQL: #{M} has no association `#{key.id}`. Its associations: #{names.empty? ? "none".id : names.join(", ").id}."
            end
          end
        %}
      end
    end
  end
end
