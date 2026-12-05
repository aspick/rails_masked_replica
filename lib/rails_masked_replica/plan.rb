# frozen_string_literal: true

module RailsMaskedReplica
  # Decides, from the tags in the source comments, which tables are copied and how each column is copied.
  #
  # Everything is fail-closed: a table is copied only with exactly one [<prefix>:sync] tag, and a column
  # only with exactly one known column tag. Anything else is left out and reported as a Problem.
  class Plan
    PLAIN_COLUMN_MODES = %w[public hash exclude].freeze
    COLUMN_MODES = [*PLAIN_COLUMN_MODES, "keys"].freeze
    TABLE_TAG = "sync"

    Column = Struct.new(:name, :mode, :keys, :target_type, :description, keyword_init: true) do
      def hashed?
        mode == :hash
      end

      def keys?
        mode == :keys
      end

      def target_comment
        note =
          case mode
          when :hash then "(masked: HMAC-SHA256 hex)"
          when :keys then "(only keys: #{keys.join(", ")})"
          end
        text = [description, note].compact.join(" ")
        text.empty? ? nil : text
      end
    end

    Table = Struct.new(:name, :description, :columns, :primary_key, :partitioned, keyword_init: true)

    # blocking: the problem keeps the whole table out of the copy (otherwise only the column is left out).
    Problem = Struct.new(:table, :column, :code, :message, :blocking, keyword_init: true) do
      def to_s
        "#{[table, column].compact.join(".")}: #{message}"
      end
    end

    # The tag of a column: a mode (:public, :hash, :exclude, :keys) or a problem code with a message.
    ColumnTag = Struct.new(:mode, :keys, :code, :message, keyword_init: true) do
      def valid?
        !mode.nil?
      end
    end

    # A jsonb column, to check a tag that is not yet on a column.
    ANY_COLUMN = Catalog::ColumnInfo.new(type_schema: "pg_catalog", type_name: "jsonb")
    private_constant :ANY_COLUMN

    class << self
      # The tag for name and keys (see RailsMaskedReplica.tag), checked by reading it back with the same
      # rules the sync uses: it must be valid and give back exactly the name and keys it was built from.
      def build_tag(name, keys, prefix:)
        name = name.to_s
        keys = keys.flatten.map(&:to_s)
        args = keys unless keys.empty? && name != "keys"
        tag = Tags.format(prefix, name, args)
        parsed = Tags.parse(tag, prefix: prefix)
        read_back = parsed.tags == [Tags::Tag.new(name, args)]
        problem = if name == "keys" && !read_back
                    "keys cannot be empty, start or end with spaces, or contain ( ) [ ] or a comma"
                  elsif !read_back
                    "#{name.inspect} is not a tag name"
                  elsif name == "keys" && keys.uniq.size < keys.size
                    "keys are listed more than once"
                  elsif name == TABLE_TAG
                    table_tag_problems(parsed, prefix: prefix).first&.last
                  else
                    column_tag(parsed, ANY_COLUMN, prefix: prefix).message
                  end
        return tag unless problem

        raise ArgumentError, "tag(#{[name.to_sym, *keys].map(&:inspect).join(", ")}): #{problem}"
      end

      # The plan for the database behind connection. The sync and lint both read it this way.
      def read(connection, config)
        new(Catalog.new(connection, schema: config.source_schema).tables,
            prefix: config.tag_prefix, reserved_names: config.bookkeeping_tables)
      end

      # A table is synced when its comment has tags and none of them is a problem.
      def table_synced?(parsed, prefix:)
        parsed.tagged? && table_tag_problems(parsed, prefix: prefix).empty?
      end

      # Problems of a table comment as [code, message] pairs.
      def table_tag_problems(parsed, prefix:)
        return [[:malformed_tag, "table comment has a malformed #{Tags.hint(prefix)} tag"]] if parsed.malformed?

        problems = parsed.tags.reject { |tag| tag.name == TABLE_TAG }.map do |tag|
          [COLUMN_MODES.include?(tag.name) ? :column_tag_on_table : :unknown_tag,
           "table comment has #{Tags.format(prefix, tag.name)}, only #{Tags.format(prefix, TABLE_TAG)} " \
           "belongs on a table"]
        end
        syncs = parsed.tags.select { |tag| tag.name == TABLE_TAG }
        if syncs.size > 1
          problems << [:multiple_tags, "table comment has more than one #{Tags.hint(prefix)} tag"]
        elsif syncs.any?(&:args)
          problems << [:invalid_arguments, "#{Tags.format(prefix, TABLE_TAG)} takes no arguments"]
        end
        problems
      end

      def column_tag(parsed, column, prefix:)
        return problem_tag(:malformed_tag, "comment has a malformed #{Tags.hint(prefix)} tag") if parsed.malformed?
        return problem_tag(:untagged, "has no #{Tags.hint(prefix)} tag") if parsed.tags.empty?
        return problem_tag(:multiple_tags, "has more than one #{Tags.hint(prefix)} tag") if parsed.tags.size > 1

        tag = parsed.tags.first
        case tag.name
        when *PLAIN_COLUMN_MODES
          return ColumnTag.new(mode: tag.name.to_sym) unless tag.args

          problem_tag(:invalid_arguments, "#{Tags.format(prefix, tag.name)} takes no arguments")
        when "keys"
          keys_tag(tag, column, prefix)
        when TABLE_TAG
          problem_tag(:table_tag_on_column, "#{Tags.format(prefix, TABLE_TAG)} belongs on the table")
        else
          problem_tag(:unknown_tag, "has an unknown tag #{Tags.format(prefix, tag.name)}")
        end
      end

      private

      def keys_tag(tag, column, prefix)
        keys = tag.args
        if keys.nil? || keys.empty? || keys.any?(&:empty?)
          return problem_tag(:invalid_arguments, "#{Tags.format(prefix, "keys")} needs a comma-separated list of keys")
        end
        return problem_tag(:keys_on_non_json, "#{Tags.format(prefix, "keys")} needs a json or jsonb column") \
          unless column.json?

        ColumnTag.new(mode: :keys, keys: keys.uniq)
      end

      def problem_tag(code, message)
        ColumnTag.new(code: code, message: message)
      end
    end

    attr_reader :tables, :problems

    def initialize(catalog_tables, prefix:, reserved_names: [])
      @prefix = prefix
      @reserved_names = reserved_names
      @tables = []
      @problems = []
      catalog_tables.each { |info| plan_table(info) }
      reject_name_conflicts
    end

    def table_names
      tables.map(&:name)
    end

    def uses_hash?
      tables.any? { |table| table.columns.any?(&:hashed?) }
    end

    private

    def plan_table(info)
      parsed = Tags.parse(info.comment, prefix: @prefix)
      self.class.table_tag_problems(parsed, prefix: @prefix).each do |code, message|
        add_problem(info.name, nil, code, message, blocking: true)
      end
      synced = self.class.table_synced?(parsed, prefix: @prefix)

      columns = info.columns.filter_map { |column| plan_column(info, column, synced: synced) }
      return unless synced && primary_key_usable?(info, columns)

      if @reserved_names.include?(info.name)
        add_problem(info.name, nil, :reserved_name, "table name is used by the sync bookkeeping tables", blocking: true)
        return
      end

      @tables << Table.new(
        name: info.name,
        description: parsed.description,
        columns: columns.reject { |column| column.mode == :exclude },
        primary_key: info.primary_key,
        partitioned: info.partitioned
      )
    end

    # The sync creates "<table>_new" and the primary keys "<table>_pkey" and "<table>_new_pkey" next to
    # each synced table. A synced table with one of those names would be dropped or fail every run.
    def reject_name_conflicts
      derived = @tables.to_h do |table|
        working = Identifiers.working_table(table.name)
        [table.name, [working, Identifiers.primary_key(table.name), Identifiers.primary_key(working)]]
      end
      @tables.reject! do |table|
        owner, = derived.find { |name, names| name != table.name && names.include?(table.name) }
        next false unless owner

        add_problem(table.name, nil, :name_conflict,
                    "table name is used by the sync for the working table or primary key of #{owner}", blocking: true)
        true
      end
    end

    # Untagged columns are reported only in synced tables; broken tags are reported everywhere.
    def plan_column(info, column, synced:)
      parsed = Tags.parse(column.comment, prefix: @prefix)
      tag = self.class.column_tag(parsed, column, prefix: @prefix)
      unless tag.valid?
        add_problem(info.name, column.name, tag.code, tag.message, blocking: false) if synced || tag.code != :untagged
        return nil
      end

      Column.new(
        name: column.name,
        mode: tag.mode,
        keys: tag.keys,
        target_type: target_type(column, tag.mode),
        description: parsed.description
      )
    end

    def primary_key_usable?(info, columns)
      if info.primary_key.empty?
        add_problem(info.name, nil, :no_primary_key, "table has no primary key", blocking: true)
        return false
      end

      public_names = columns.select { |column| column.mode == :public }.map(&:name)
      hidden = info.primary_key - public_names
      return true if hidden.empty?

      add_problem(info.name, nil, :primary_key_not_public,
                  "primary key #{hidden.join(", ")} must be tagged #{Tags.format(@prefix, "public")}", blocking: true)
      false
    end

    def target_type(column, mode)
      case mode
      when :hash then "text"
      when :keys then "jsonb"
      else column.builtin? ? column.type_sql : "text"
      end
    end

    def add_problem(table, column, code, message, blocking:)
      @problems << Problem.new(table: table, column: column, code: code, message: message, blocking: blocking)
    end
  end
end
