# frozen_string_literal: true

module RailsMaskedReplica
  # One sync run: lock, read the tags, drop tables that are no longer copied, copy every tagged table.
  class Syncer
    def initialize(config)
      @config = config
    end

    def run
      report = Report.new
      Connections.with_source_and_target(@config) { |source, target| locked_run(source, target, report) }
      report
    rescue Error => e
      report.fail!(e.message)
      report
    rescue PG::Error => e
      report.fail!(DatabaseError.from(e, phase: "sync").message)
      report
    rescue StandardError => e
      unexpected(report, e)
      report
    ensure
      finish(report)
    end

    private

    def locked_run(source, target, report)
      unless DatabaseError.guard(phase: "lock") { lock_acquired?(target) }
        logger&.info("another run holds the lock, skipping")
        report.skip!
        return
      end

      begin
        sync(source, target, report)
      ensure
        unlock(target)
      end
    end

    def sync(source, target, report)
      status = StatusStore.new(target, @config)
      run_id = DatabaseError.guard(phase: "status") do
        status.prepare!
        status.start_run
      end
      begin
        copy_all(source, target, status, report)
        report.finish!
      rescue Error => e
        report.fail!(e.message)
      rescue PG::Error => e
        report.fail!(DatabaseError.from(e, phase: "sync").message)
      rescue StandardError => e
        unexpected(report, e)
      ensure
        record_run(status, run_id, report)
      end
    end

    # Messages of unexpected errors may quote data; the class and the backtrace locate the bug.
    def unexpected(report, error)
      logger&.error("unexpected #{error.class} at #{Array(error.backtrace).first(5).join(" < ")}")
      report.fail!("unexpected error (#{error.class})")
    end

    def copy_all(source, target, status, report)
      schema = TargetSchema.new(target, @config)
      entries = status.entries
      # A run stopped half way (a crash, a dyno stopped at the end of its time) leaves "<table>_new" behind.
      schema.drop(*entries.map { |entry| Identifiers.working_table(entry.table_name) })

      source.exec("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
      # The first statement takes the snapshot that every table is read from.
      report.data_as_of = source.exec("SELECT now()").getvalue(0, 0)

      plan = Plan.read(source, @config)
      report.problems.concat(plan.problems)
      plan.problems.each { |problem| logger&.warn("tag problem: #{problem}") }
      hmac_key = @config.verified_hmac_key if plan.uses_hash?

      # Tables that lost their sync tag, were dropped from the source or now have a blocking problem.
      planned = plan.table_names
      entries.reject { |entry| planned.include?(entry.table_name) }.each do |entry|
        drop_table(schema, status, entry.table_name, report)
      end

      copier = TableCopier.new(source: source, target: target, status: status, config: @config,
                               data_as_of: report.data_as_of, hmac_key: hmac_key)
      plan.tables.each { |table| report.tables << copier.copy(table) }
      source.exec("COMMIT")
    end

    def drop_table(schema, status, name, report)
      schema.replacing do
        schema.drop(name, Identifiers.working_table(name))
        status.forget(name)
      end
      logger&.info("dropped #{name} (no longer synced)")
      report.dropped_tables << name
    rescue PG::Error => e
      message = DatabaseError.from(e, phase: "drop", table: name).message
      logger&.warn("could not drop #{name}: #{message}")
      report.tables << Report::TableResult.new(name: name, status: :drop_failed, error: message)
    end

    def record_run(status, run_id, report)
      status.finish_run(run_id, report)
    rescue PG::Error => e
      logger&.warn("could not record the run: #{DatabaseError.from(e, phase: "status").message}")
    end

    def lock_acquired?(target)
      target.exec_params("SELECT pg_try_advisory_lock($1)", [@config.advisory_lock_key]).getvalue(0, 0) == "t"
    end

    def unlock(target)
      target.exec_params("SELECT pg_advisory_unlock($1)", [@config.advisory_lock_key])
    rescue PG::Error
      nil # The lock goes away with the connection.
    end

    def finish(report)
      logger&.public_send(report.failed? ? :error : :info, "run finished: #{report.summary}")
      return if report.skipped?

      call(@config.on_complete, report)
      call(@config.on_failure, report) if report.failed?
    end

    def call(callback, report)
      callback&.call(report)
    rescue StandardError => e
      logger&.error("callback raised #{e.class}")
    end

    def logger
      @config.logger
    end
  end
end
