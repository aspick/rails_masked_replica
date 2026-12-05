# frozen_string_literal: true

module RailsMaskedReplica
  # Reads tables, columns, types, primary keys and comments of one schema from pg_catalog.
  class Catalog
    # partitioned: a partitioned table (read with its partitions); other tables are read without
    # the rows of tables that inherit from them.
    TableInfo = Struct.new(:name, :comment, :columns, :primary_key, :partitioned, keyword_init: true)

    ColumnInfo = Struct.new(
      :name, :comment, :type_sql, :type_name, :type_schema, :element_type_schema, :key_position,
      keyword_init: true
    ) do
      # Types from pg_catalog can be recreated anywhere. Extension types (ltree, citext),
      # enums, domains and composite types may not exist on the target and are copied as text.
      # reg* types are looked up by name on input, so they are copied as text too.
      def builtin?
        type_schema == "pg_catalog" &&
          (element_type_schema.nil? || element_type_schema == "pg_catalog") &&
          !type_name.start_with?("reg", "_reg")
      end

      def json?
        type_schema == "pg_catalog" && %w[json jsonb].include?(type_name)
      end

      def primary_key?
        !key_position.nil?
      end
    end

    QUERY = <<~SQL
      SELECT c.relname AS table_name,
             c.relkind = 'p' AS partitioned,
             obj_description(c.oid, 'pg_class') AS table_comment,
             a.attname AS column_name,
             col_description(c.oid, a.attnum) AS column_comment,
             format_type(a.atttypid, a.atttypmod) AS type_sql,
             t.typname AS type_name,
             tn.nspname AS type_schema,
             etn.nspname AS element_type_schema,
             array_position(pk.conkey, a.attnum) AS key_position
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
      JOIN pg_type t ON t.oid = a.atttypid
      JOIN pg_namespace tn ON tn.oid = t.typnamespace
      LEFT JOIN pg_type et ON et.oid = t.typelem AND t.typcategory = 'A'
      LEFT JOIN pg_namespace etn ON etn.oid = et.typnamespace
      LEFT JOIN pg_constraint pk ON pk.conrelid = c.oid AND pk.contype = 'p'
      WHERE n.nspname = $1
        AND c.relkind IN ('r', 'p')
        AND NOT c.relispartition
      ORDER BY c.relname, a.attnum
    SQL

    def initialize(connection, schema:)
      @connection = connection
      @schema = schema
    end

    def tables
      rows = @connection.exec_params(QUERY, [@schema]).to_a
      rows.group_by { |row| row["table_name"] }.map do |name, table_rows|
        columns = table_rows.map { |row| column_from(row) }
        TableInfo.new(
          name: name,
          comment: table_rows.first["table_comment"],
          columns: columns,
          primary_key: columns.select(&:primary_key?).sort_by(&:key_position).map(&:name),
          partitioned: table_rows.first["partitioned"] == "t"
        )
      end
    end

    private

    def column_from(row)
      ColumnInfo.new(
        name: row["column_name"],
        comment: row["column_comment"],
        type_sql: row["type_sql"],
        type_name: row["type_name"],
        type_schema: row["type_schema"],
        element_type_schema: row["element_type_schema"],
        key_position: row["key_position"]&.to_i
      )
    end
  end
end
