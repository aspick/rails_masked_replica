# frozen_string_literal: true

module RailsMaskedReplica
  # One sync run: lock, read the tags, drop tables that are no longer copied, copy every tagged table.
  class Syncer
    def initialize(config)
      @config = config
    end

    def run
      report = Report.new
      execute(report)
      report
    rescue Error => e
      report.fail!(e.message)
      report
    rescue StandardError => e
      # Messages of unexpected errors may quote data; the class and the backtrace locate the bug.
      logger&.error("unexpected #{e.class} at #{Array(e.backtrace).first(5).join(" < ")}")
      report.fail!("unexpected error (#{e.class})")
      report
    ensure
      finish(report)
    end

    private

    def execute(report)
      Connections.with_target(@config) do |target|
        Connections.with_source(@config) do |source|
          Connections.ensure_different_databases!(source, target, source_params: @config.source_params,
                                                                  target_params: @config.target_params)
          locked_run(source, target, report)
        end
      end
    end

    def locked_run(source, target, report)
      unless lock_acquired?(target)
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
      status = StatusStore.new(target, schema: @config.target_schema, status_table: @config.status_table,
                                       runs_table: @config.runs_table)
      status.prepare!
      run_id = status.start_run
      begin
        copy_all(source, target, status, report)
        report.finish!
      rescue Error => e
        report.fail!(e.message)
      rescue PG::Error => e
        report.fail!(DatabaseError.from(e, phase: "sync").message)
      ensure
        record_run(status, run_id, report)
      end
    end

    def record_run(status, run_id, report)
      status.finish_run(run_id, report)
    rescue PG::Error => e
      logger&.warn("could not record the run: #{DatabaseError.from(e, phase: "status").message}")
    end

    def copy_all(source, target, status, report)
      drop_leftover_working_tables(target, status)

      source.exec("SET default_transaction_read_only = on")
      source.exec("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
      # The first statement takes the snapshot that every table is read from.
      report.data_as_of = source.exec("SELECT now()").getvalue(0, 0)

      plan = Plan.build(Catalog.new(source, schema: @config.source_schema).tables,
                        prefix: @config.tag_prefix, reserved_names: [@config.status_table, @config.runs_table])
      report.add_problems(plan.problems)
      plan.problems.each { |problem| logger&.warn("tag problem: #{problem}") }
      hmac_key = verified_hmac_key(plan)

      drop_unplanned_tables(target, status, plan, report)
      copier = TableCopier.new(source: source, target: target, status: status, config: @config,
                               data_as_of: report.data_as_of, hmac_key: hmac_key)
      plan.tables.each { |table| report.tables << copier.copy(table) }
      source.exec("COMMIT")
    end

    def verified_hmac_key(plan)
      return nil unless plan.uses_hash?

      key = @config.resolved_hmac_key
      if key.nil? || key.bytesize < Configuration::MIN_HMAC_KEY_BYTES
        raise ConfigurationError, "columns tagged hash need an HMAC key of at least " \
                                  "#{Configuration::MIN_HMAC_KEY_BYTES} bytes (#{Configuration::HMAC_KEY_ENV})"
      end
      key
    end

    # A run stopped half way (a crash, a dyno stopped at the end of its time) leaves "<table>_new" behind.
    def drop_leftover_working_tables(target, status)
      status.entries.each do |entry|
        target.exec("DROP TABLE IF EXISTS #{target_name(Identifiers.working_table(entry.table_name))}")
      end
    end

    # Tables that lost their sync tag, were dropped from the source or now have a blocking problem.
    def drop_unplanned_tables(target, status, plan, report)
      status.entries.each do |entry|
        next if plan.table_names.include?(entry.table_name)

        drop_table(target, status, entry.table_name, report)
      end
    end

    def drop_table(target, status, name, report)
      target.transaction do |connection|
        connection.exec_params("SELECT set_config('lock_timeout', $1, true)", [@config.lock_timeout])
        connection.exec("DROP TABLE IF EXISTS #{target_name(name)}")
        connection.exec("DROP TABLE IF EXISTS #{target_name(Identifiers.working_table(name))}")
        status.forget(name)
      end
      logger&.info("dropped #{name} (no longer synced)")
      report.dropped_tables << name
    rescue PG::Error => e
      message = DatabaseError.from(e, phase: "drop", table: name).message
      logger&.warn("could not drop #{name}: #{message}")
      report.tables << Report::TableResult.new(name: name, status: :drop_failed, error: message)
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
      return if report.nil?

      logger&.public_send(report.status == :failed ? :error : :info, "run finished: #{report.summary}")
      return if report.skipped?

      call(@config.on_complete, report)
      call(@config.on_failure, report) if report.status == :failed
    end

    def call(callback, report)
      callback&.call(report)
    rescue StandardError => e
      logger&.error("callback raised #{e.class}")
    end

    def target_name(name)
      Identifiers.qualified(@config.target_schema, name)
    end

    def logger
      @config.logger
    end
  end
end
