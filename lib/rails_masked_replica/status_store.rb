# frozen_string_literal: true

module RailsMaskedReplica
  # The bookkeeping tables on the target.
  #
  # The status table has one row per table this gem manages. A row is written before the gem creates
  # anything for that table, so the row doubles as the record of ownership: only tables listed here
  # are ever dropped from the target.
  class StatusStore
    RUN_HISTORY_DAYS = 30

    Entry = Struct.new(:table_name, :state, :row_count, keyword_init: true)

    def initialize(connection, schema:, status_table:, runs_table:)
      @connection = connection
      @schema = schema
      @status_table = Identifiers.qualified(schema, status_table)
      @runs_table = Identifiers.qualified(schema, runs_table)
    end

    def prepare!
      @connection.exec("CREATE SCHEMA IF NOT EXISTS #{Identifiers.quote(@schema)}")
      @connection.exec(<<~SQL)
        CREATE TABLE IF NOT EXISTS #{@status_table} (
          table_name text PRIMARY KEY,
          state text NOT NULL,
          row_count bigint,
          previous_row_count bigint,
          duration_ms integer,
          data_as_of timestamptz,
          synced_at timestamptz,
          attempted_at timestamptz NOT NULL,
          error text
        )
      SQL
      @connection.exec(<<~SQL)
        CREATE TABLE IF NOT EXISTS #{@runs_table} (
          id bigserial PRIMARY KEY,
          started_at timestamptz NOT NULL,
          finished_at timestamptz,
          status text NOT NULL,
          data_as_of timestamptz,
          tables_synced integer,
          tables_failed integer,
          tables_dropped integer,
          problems integer,
          error text
        )
      SQL
      comment_bookkeeping_tables
    end

    def entries
      @connection.exec("SELECT table_name, state, row_count FROM #{@status_table} ORDER BY table_name").map do |row|
        Entry.new(table_name: row["table_name"], state: row["state"], row_count: row["row_count"]&.to_i)
      end
    end

    def entry(table_name)
      row = @connection.exec_params(
        "SELECT table_name, state, row_count FROM #{@status_table} WHERE table_name = $1", [table_name]
      ).first
      row && Entry.new(table_name: row["table_name"], state: row["state"], row_count: row["row_count"]&.to_i)
    end

    def start_run
      @connection.exec(
        "UPDATE #{@runs_table} SET status = 'interrupted', finished_at = now() WHERE status = 'running'"
      )
      @connection.exec_params(
        "DELETE FROM #{@runs_table} WHERE started_at < now() - make_interval(days => $1)", [RUN_HISTORY_DAYS]
      )
      @connection.exec("INSERT INTO #{@runs_table} (started_at, status) VALUES (now(), 'running') RETURNING id")
                 .getvalue(0, 0).to_i
    end

    def finish_run(run_id, report)
      params = [run_id, report.status.to_s, report.data_as_of, report.synced_tables.size, report.failed_tables.size,
                report.dropped_tables.size, report.problems.size, report.error]
      @connection.exec_params(<<~SQL, params)
        UPDATE #{@runs_table}
        SET finished_at = now(), status = $2, data_as_of = $3, tables_synced = $4, tables_failed = $5,
            tables_dropped = $6, problems = $7, error = $8
        WHERE id = $1
      SQL
    end

    def begin_table(table_name)
      @connection.exec_params(<<~SQL, [table_name])
        INSERT INTO #{@status_table} (table_name, state, attempted_at) VALUES ($1, 'copying', now())
        ON CONFLICT (table_name) DO UPDATE SET state = 'copying', attempted_at = now()
      SQL
    end

    # Runs inside the swap transaction, so the status changes together with the table.
    def table_synced(table_name, row_count:, previous_row_count:, duration_ms:, data_as_of:)
      @connection.exec_params(<<~SQL, [table_name, row_count, previous_row_count, duration_ms, data_as_of])
        UPDATE #{@status_table}
        SET state = 'synced', row_count = $2, previous_row_count = $3, duration_ms = $4,
            data_as_of = $5, synced_at = now(), error = NULL
        WHERE table_name = $1
      SQL
    end

    def table_failed(table_name, error)
      @connection.exec_params(
        "UPDATE #{@status_table} SET state = 'failed', error = $2 WHERE table_name = $1", [table_name, error]
      )
    end

    def forget(table_name)
      @connection.exec_params("DELETE FROM #{@status_table} WHERE table_name = $1", [table_name])
    end

    private

    def comment_bookkeeping_tables
      status = "Written by rails_masked_replica: one row per replicated table. data_as_of is the time of the " \
               "source snapshot the table was copied from; state is synced, copying or failed " \
               "(a failed table keeps its previous copy)."
      runs = "Written by rails_masked_replica: one row per sync run (kept #{RUN_HISTORY_DAYS} days)."
      @connection.exec("COMMENT ON TABLE #{@status_table} IS #{@connection.escape_literal(status)}")
      @connection.exec("COMMENT ON TABLE #{@runs_table} IS #{@connection.escape_literal(runs)}")
    end
  end
end
