# frozen_string_literal: true

require "openssl"

module RailsMaskedReplica
  # Copies one table: COPY out of the source, mask, COPY into "<table>_new" on the target, then swap.
  #
  # Rows are streamed one at a time, so memory use does not depend on the size of the table.
  # Rows of tables without hashed columns pass through as they are; only tables with hashed columns
  # are decoded into fields.
  class TableCopier
    SAVEPOINT = "rails_masked_replica_table"

    def initialize(source:, target:, status:, config:, data_as_of:, hmac_key:)
      @source = source
      @target = target
      @schema = TargetSchema.new(target, config)
      @target_schema = config.target_schema
      @source_schema = config.source_schema
      @status = status
      @logger = config.logger
      @data_as_of = data_as_of
      @hmac = OpenSSL::HMAC.new(hmac_key, "SHA256") if hmac_key
      @decoder = PG::TextDecoder::CopyRow.new
      @encoder = PG::TextEncoder::CopyRow.new
    end

    def copy(table)
      started = monotonic_ms
      phase = "prepare"
      entry = @status.entry(table.name)
      conflict = unmanaged_conflict(table) unless entry
      return failed(table, conflict, started) if conflict

      @status.begin_table(table.name)
      working = Identifiers.working_table(table.name)
      phase = "create"
      @schema.drop(working)
      @target.exec(create_sql(table, working))
      phase = "copy"
      rows = stream(table, working)
      phase = "primary key"
      @target.exec(primary_key_sql(table, working))
      phase = "comments"
      comments = comments_sql(table, working)
      @target.exec(comments) unless comments.empty?
      phase = "analyze"
      @target.exec("ANALYZE #{@schema.name(working)}")
      phase = "swap"
      duration_ms = monotonic_ms - started
      swap(table, working, rows: rows, previous: entry&.row_count, duration_ms: duration_ms)

      @logger&.info("synced #{table.name} rows=#{rows} previous=#{entry&.row_count.inspect} duration_ms=#{duration_ms}")
      Report::TableResult.new(name: table.name, status: :synced, rows: rows, previous_rows: entry&.row_count,
                              duration_ms: duration_ms)
    rescue PG::Error => e
      error = DatabaseError.from(e, phase: phase, table: table.name)
      recover(table)
      failed(table, error.message, started)
    end

    private

    def unmanaged_conflict(table)
      names = PG::TextEncoder::Array.new.encode([table.name, Identifiers.working_table(table.name)])
      taken = @target.exec_params(<<~SQL, [@target_schema, names])
        SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = $1 AND c.relname = ANY ($2::text[])
      SQL
      return nil if taken.ntuples.zero?

      "the target already has #{taken.column_values(0).join(", ")}, which rails_masked_replica does not manage"
    end

    def create_sql(table, working)
      columns = table.columns.map { |column| "#{Identifiers.quote(column.name)} #{column.target_type}" }
      "CREATE TABLE #{@schema.name(working)} (#{columns.join(", ")})"
    end

    def stream(table, working)
      hashed = table.columns.each_index.select { |index| table.columns[index].hashed? }
      decoder, encoder = hashed.empty? ? [nil, nil] : [@decoder, @encoder]
      column_list = table.columns.map { |column| Identifiers.quote(column.name) }.join(", ")

      @source.exec("SAVEPOINT #{SAVEPOINT}")
      @in_savepoint = true
      @target.exec("COPY #{@schema.name(working)} (#{column_list}) FROM STDIN")
      @target_copying = true

      rows = 0
      @source.copy_data("COPY (#{select_sql(table)}) TO STDOUT") do
        while (row = @source.get_copy_data(false, decoder))
          hashed.each { |index| row[index] = hmac(row[index]) unless row[index].nil? }
          @target.put_copy_data(row, encoder)
          rows += 1
        end
      end

      @target_copying = false
      @target.put_copy_end
      @target.get_last_result
      @source.exec("RELEASE SAVEPOINT #{SAVEPOINT}")
      @in_savepoint = false
      rows
    end

    def hmac(value)
      @hmac.reset.update(value).hexdigest
    end

    def select_sql(table)
      expressions = table.columns.map { |column| select_expression(column) }
      only = table.partitioned ? "" : "ONLY "
      "SELECT #{expressions.join(", ")} FROM #{only}#{Identifiers.qualified(@source_schema, table.name)}"
    end

    # [<prefix>:keys(a,b)] keeps only the listed top-level keys of a JSON object. Values that are
    # not objects (arrays, scalars) become NULL, because their contents cannot be checked by key.
    def select_expression(column)
      name = Identifiers.quote(column.name)
      return name unless column.keys?

      keys = column.keys.map { |key| @source.escape_literal(key) }.join(", ")
      "CASE WHEN jsonb_typeof(#{name}::jsonb) = 'object' THEN COALESCE(" \
        "(SELECT jsonb_object_agg(e.key, e.value) FROM jsonb_each(#{name}::jsonb) AS e WHERE e.key IN (#{keys})), " \
        "'{}'::jsonb) END AS #{name}"
    end

    def primary_key_sql(table, working)
      columns = table.primary_key.map { |name| Identifiers.quote(name) }.join(", ")
      "ALTER TABLE #{@schema.name(working)} ADD CONSTRAINT " \
        "#{Identifiers.quote(Identifiers.primary_key(working))} PRIMARY KEY (#{columns})"
    end

    def comments_sql(table, working)
      statements = []
      if table.description
        statements << "COMMENT ON TABLE #{@schema.name(working)} IS #{@target.escape_literal(table.description)}"
      end
      table.columns.each do |column|
        comment = column.target_comment
        next unless comment

        statements << "COMMENT ON COLUMN #{@schema.name(working)}.#{Identifiers.quote(column.name)} " \
                      "IS #{@target.escape_literal(comment)}"
      end
      statements.join(";\n")
    end

    # Statements that give the working table ($2) the grants of the previous copy ($1): the grants on
    # the table and on the columns that are still copied ($3). When there is a previous copy, the default
    # privileges the working table was created with are revoked first, so that a REVOKE made on a copy
    # stays. The owner's own privileges are left alone (the sync role owns the working table).
    GRANTS_SQL = <<~SQL
      WITH working AS (
        SELECT relacl, relowner FROM pg_class WHERE oid = to_regclass($2::text)
      ), previous AS (
        SELECT oid, relacl FROM pg_class WHERE oid = to_regclass($1::text)
      ), acls AS (
        SELECT false AS granting, NULL::name AS column_name, w.relacl AS acl
        FROM working w WHERE EXISTS (SELECT FROM previous)
        UNION ALL
        SELECT true, NULL, p.relacl FROM previous p
        UNION ALL
        SELECT true, att.attname, att.attacl
        FROM previous p JOIN pg_attribute att ON att.attrelid = p.oid
        WHERE att.attname = ANY ($3::text[])
      )
      SELECT DISTINCT s.granting,
        CASE WHEN s.granting
          THEN format('GRANT %s%s ON TABLE %s TO %s%s', a.privilege_type,
                      CASE WHEN s.column_name IS NULL THEN '' ELSE format(' (%I)', s.column_name) END, $2::text,
                      g.name, CASE WHEN a.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END)
          ELSE format('REVOKE ALL ON TABLE %s FROM %s', $2::text, g.name)
        END AS statement
      FROM acls s, aclexplode(s.acl) a, working w,
        LATERAL (SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END AS name) g
      WHERE a.grantee <> w.relowner
      ORDER BY s.granting
    SQL
    private_constant :GRANTS_SQL

    # Readers of the old table keep reading it until the swap, and keep the grants they had.
    def swap(table, working, rows:, previous:, duration_ms:)
      old_key = Identifiers.quote(Identifiers.primary_key(working))
      new_key = Identifiers.quote(Identifiers.primary_key(table.name))
      columns = PG::TextEncoder::Array.new.encode(table.columns.map(&:name))
      @schema.replacing do |connection|
        grants = connection.exec_params(GRANTS_SQL, [@schema.name(table.name), @schema.name(working), columns])
        connection.exec([*grants.column_values(1), <<~SQL].join(";\n"))
          DROP TABLE IF EXISTS #{@schema.name(table.name)};
          ALTER TABLE #{@schema.name(working)} RENAME TO #{Identifiers.quote(table.name)};
          ALTER TABLE #{@schema.name(table.name)} RENAME CONSTRAINT #{old_key} TO #{new_key};
        SQL
        @status.table_synced(table.name, row_count: rows, previous_row_count: previous, duration_ms: duration_ms,
                                         data_as_of: @data_as_of)
      end
    end

    # Brings both connections back to a usable state after a failed table. A connection that cannot be
    # brought back would fail every later table, so that raises and stops the run.
    def recover(table)
      DatabaseError.guard(phase: "recovery", table: table.name) do
        if @target_copying
          @target_copying = false
          ignore_errors { @target.put_copy_end("aborted by rails_masked_replica") }
          ignore_errors { @target.discard_results }
        end
        if @in_savepoint
          @in_savepoint = false
          @source.exec("ROLLBACK TO SAVEPOINT #{SAVEPOINT}; RELEASE SAVEPOINT #{SAVEPOINT}")
        end
        @target.exec("ROLLBACK") unless @target.transaction_status == PG::PQTRANS_IDLE
        @schema.drop(Identifiers.working_table(table.name))
      end
    end

    def failed(table, message, started)
      @logger&.warn("could not sync #{table.name}: #{message}")
      DatabaseError.guard(phase: "status", table: table.name) { @status.table_failed(table.name, message) }
      Report::TableResult.new(name: table.name, status: :failed, duration_ms: monotonic_ms - started, error: message)
    end

    def ignore_errors
      yield
    rescue PG::Error
      nil
    end

    def monotonic_ms
      (Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000).round
    end
  end
end
