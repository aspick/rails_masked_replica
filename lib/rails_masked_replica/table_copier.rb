# frozen_string_literal: true

require "openssl"

module RailsMaskedReplica
  # Copies one table: COPY out of the source, mask, COPY into "<table>_new" on the target, then swap.
  #
  # Rows are streamed one at a time, so memory use does not depend on the size of the table.
  # Tables without hashed columns are passed through untouched; only tables with hashed columns
  # are decoded into fields.
  class TableCopier
    SAVEPOINT = "rails_masked_replica_table"

    def initialize(source:, target:, status:, config:, data_as_of:, hmac_key:)
      @source = source
      @target = target
      @status = status
      @config = config
      @data_as_of = data_as_of
      @hmac_key = hmac_key
      @decoder = PG::TextDecoder::CopyRow.new
      @encoder = PG::TextEncoder::CopyRow.new
    end

    def copy(table)
      started = monotonic_ms
      @phase = "prepare"
      @in_savepoint = false
      @target_copying = false
      conflict = unmanaged_conflict(table)
      return failed(table, conflict, started) if conflict

      @status.begin_table(table.name)
      working = Identifiers.working_table(table.name)
      @target.exec("DROP TABLE IF EXISTS #{target_name(working)}")
      @target.exec(create_sql(table, working))
      rows = stream(table, working)
      finish_table(table, working)
      previous = @status.entry(table.name)&.row_count
      swap(table, working, rows: rows, previous: previous, duration_ms: monotonic_ms - started)
      @config.logger&.info("synced #{table.name} rows=#{rows} previous=#{previous.inspect} " \
                           "duration_ms=#{monotonic_ms - started}")
      Report::TableResult.new(name: table.name, status: :synced, rows: rows, previous_rows: previous,
                              duration_ms: monotonic_ms - started)
    rescue PG::Error => e
      error = DatabaseError.from(e, phase: @phase || "copy", table: table.name)
      recover(table)
      failed(table, error.message, started)
    end

    private

    def unmanaged_conflict(table)
      return nil if @status.entry(table.name)

      names = [table.name, Identifiers.working_table(table.name)]
      taken = @target.exec_params(<<~SQL, [@config.target_schema, PG::TextEncoder::Array.new.encode(names)])
        SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = $1 AND c.relname = ANY ($2::text[])
      SQL
      return nil if taken.ntuples.zero?

      "the target already has #{taken.column_values(0).join(", ")}, which rails_masked_replica does not manage"
    end

    def create_sql(table, working)
      @phase = "create"
      columns = table.columns.map { |column| "#{Identifiers.quote(column.name)} #{column.target_type}" }
      "CREATE TABLE #{target_name(working)} (#{columns.join(", ")})"
    end

    def stream(table, working)
      @phase = "copy"
      hashed = table.columns.each_index.select { |index| table.columns[index].hashed? }
      column_list = table.columns.map { |column| Identifiers.quote(column.name) }.join(", ")

      @source.exec("SAVEPOINT #{SAVEPOINT}")
      @in_savepoint = true
      @target.exec("COPY #{target_name(working)} (#{column_list}) FROM STDIN")
      @target_copying = true

      @source.copy_data("COPY (#{select_sql(table)}) TO STDOUT") do
        hashed.empty? ? pass_through : copy_with_hashes(hashed)
      end

      @target_copying = false
      @target.put_copy_end
      @target.get_last_result
      @source.exec("RELEASE SAVEPOINT #{SAVEPOINT}")
      @in_savepoint = false
      @rows
    end

    def pass_through
      @rows = 0
      while (line = @source.get_copy_data)
        @target.put_copy_data(line)
        @rows += 1
      end
    end

    def copy_with_hashes(hashed)
      @rows = 0
      while (fields = @source.get_copy_data(false, @decoder))
        hashed.each { |index| fields[index] = hmac(fields[index]) unless fields[index].nil? }
        @target.put_copy_data(fields, @encoder)
        @rows += 1
      end
    end

    def hmac(value)
      OpenSSL::HMAC.hexdigest("SHA256", @hmac_key, value)
    end

    def select_sql(table)
      expressions = table.columns.map { |column| select_expression(column) }
      "SELECT #{expressions.join(", ")} FROM #{Identifiers.qualified(@config.source_schema, table.name)}"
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

    def finish_table(table, working)
      @phase = "primary key"
      primary_key = table.primary_key.map { |name| Identifiers.quote(name) }.join(", ")
      @target.exec("ALTER TABLE #{target_name(working)} ADD CONSTRAINT " \
                   "#{Identifiers.quote(Identifiers.primary_key(working))} PRIMARY KEY (#{primary_key})")

      @phase = "comments"
      if table.description
        @target.exec("COMMENT ON TABLE #{target_name(working)} IS #{@target.escape_literal(table.description)}")
      end
      table.columns.each do |column|
        comment = column.target_comment
        next unless comment

        @target.exec("COMMENT ON COLUMN #{target_name(working)}.#{Identifiers.quote(column.name)} " \
                     "IS #{@target.escape_literal(comment)}")
      end

      @phase = "analyze"
      @target.exec("ANALYZE #{target_name(working)}")
    end

    # Readers of the old table keep reading it until the swap. lock_timeout keeps the swap from
    # queueing behind a long query (and every later query from queueing behind the swap).
    def swap(table, working, rows:, previous:, duration_ms:)
      @phase = "swap"
      @target.transaction do |connection|
        connection.exec_params("SELECT set_config('lock_timeout', $1, true)", [@config.lock_timeout])
        connection.exec("DROP TABLE IF EXISTS #{target_name(table.name)}")
        connection.exec("ALTER TABLE #{target_name(working)} RENAME TO #{Identifiers.quote(table.name)}")
        connection.exec("ALTER TABLE #{target_name(table.name)} RENAME CONSTRAINT " \
                        "#{Identifiers.quote(Identifiers.primary_key(working))} " \
                        "TO #{Identifiers.quote(Identifiers.primary_key(table.name))}")
        @status.table_synced(table.name, row_count: rows, previous_row_count: previous, duration_ms: duration_ms,
                                         data_as_of: @data_as_of)
      end
    end

    def recover(table)
      if @target_copying
        @target_copying = false
        ignore_errors { @target.put_copy_end("aborted by rails_masked_replica") }
        ignore_errors { @target.discard_results }
      end
      if @in_savepoint
        @in_savepoint = false
        @source.exec("ROLLBACK TO SAVEPOINT #{SAVEPOINT}")
        @source.exec("RELEASE SAVEPOINT #{SAVEPOINT}")
      end
      @target.exec("ROLLBACK") unless @target.transaction_status == PG::PQTRANS_IDLE
      @target.exec("DROP TABLE IF EXISTS #{target_name(Identifiers.working_table(table.name))}")
    rescue PG::Error => e
      # A connection that cannot be brought back would fail every later table: stop the run.
      raise DatabaseError.from(e, phase: "recovery", table: table.name), cause: nil
    end

    def failed(table, message, started)
      @config.logger&.warn("could not sync #{table.name}: #{message}")
      begin
        @status.table_failed(table.name, message) if @status.entry(table.name)
      rescue PG::Error => e
        raise DatabaseError.from(e, phase: "status", table: table.name), cause: nil
      end
      Report::TableResult.new(name: table.name, status: :failed, duration_ms: monotonic_ms - started, error: message)
    end

    def ignore_errors
      yield
    rescue PG::Error
      nil
    end

    def target_name(name)
      Identifiers.qualified(@config.target_schema, name)
    end

    def monotonic_ms
      (Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000).round
    end
  end
end
