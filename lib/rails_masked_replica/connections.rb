# frozen_string_literal: true

require "securerandom"

module RailsMaskedReplica
  # Opens the source and target connections and refuses to run when both point to the same database
  # (the sync drops and renames tables on the target).
  module Connections
    APPLICATION_NAME = "rails_masked_replica"

    # Values travel as text from one server to the other: pin every setting that changes the text form.
    # lc_monetary must match on both sides, because money is stored in units of the locale's fraction.
    # A run keeps statements and a transaction open for minutes: lift timeouts set for the role.
    # client_min_messages keeps the NOTICEs of IF EXISTS / IF NOT EXISTS out of the output.
    SESSION_SETTINGS = <<~SQL
      SET client_min_messages = warning;
      SET TimeZone = 'UTC';
      SET DateStyle = 'ISO, YMD';
      SET IntervalStyle = 'postgres';
      SET extra_float_digits = 3;
      SET bytea_output = 'hex';
      SET lc_monetary = 'C';
      SET xmloption = content;
      SET statement_timeout = 0;
      SET idle_in_transaction_session_timeout = 0;
    SQL

    # How the message of pg ends when a server gave no answer within connect_timeout. A failed connection
    # has no SQLSTATE, so the message is the only way to tell this from a rejected one.
    TIMEOUT_MESSAGE = /timeout expired\s*\z/

    module_function

    def connect(config, params, role:)
      raise ConfigurationError, "the #{role} database is not configured" if params.nil?

      connection = open_connection(config, params, role: role)
      connection.set_client_encoding("UTF8")
      connection.exec(SESSION_SETTINGS)
      connection.exec("SET default_transaction_read_only = on") if role == "source"
      connection
    rescue PG::Error => e
      connection&.close
      # The message of a connection error names the host and the user: keep only the class and the timeout.
      reason = [e.class.name, ("timeout" if timeout?(e))].compact.join(", ")
      raise ConfigurationError, "could not connect to the #{role} database (#{reason})", cause: nil
    end

    # Opens a connection. A server that gives no answer in time is tried again after each of
    # config.connect_retry_waits, because it may only be stalled. Any other failure (a refused connection,
    # a wrong password, an unknown database) is raised at once: waiting does not fix it.
    def open_connection(config, params, role:)
      options = { application_name: "#{APPLICATION_NAME}:#{role}", connect_timeout: config.connect_timeout }
      waits = config.connect_retry_waits.to_a
      started_at = monotonic_now
      attempt = 1
      begin
        connection = params.is_a?(Hash) ? PG.connect(params.merge(options)) : PG.connect(params.to_s, **options)
      rescue PG::ConnectionBad => e
        raise if attempt > waits.size || !timeout?(e)

        wait = waits[attempt - 1]
        config.logger&.warn("no answer from the #{role} database, trying again in #{wait}s: " \
                            "attempt=#{attempt}/#{waits.size + 1} elapsed_ms=#{elapsed_ms(started_at)}")
        sleep(wait)
        attempt += 1
        retry
      end
      if attempt > 1
        config.logger&.info("connected to the #{role} database after a retry: " \
                            "attempt=#{attempt}/#{waits.size + 1} elapsed_ms=#{elapsed_ms(started_at)}")
      end
      connection
    end

    def timeout?(error)
      error.is_a?(PG::ConnectionBad) && error.message.match?(TIMEOUT_MESSAGE)
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def elapsed_ms(started_at)
      ((monotonic_now - started_at) * 1000).round
    end

    def with_source(config, &)
      with_connection(config, config.source_params, role: "source", &)
    end

    def with_target(config, &)
      with_connection(config, config.target_params, role: "target", &)
    end

    # Connects to both databases and refuses to go on when they are the same database.
    def with_source_and_target(config)
      source_params = config.source_params
      target_params = config.target_params
      with_connection(config, target_params, role: "target") do |target|
        with_connection(config, source_params, role: "source") do |source|
          ensure_different_databases!(source, target, same_params: source_params == target_params)
          yield source, target
        end
      end
    end

    def with_connection(config, params, role:)
      connection = connect(config, params, role: role)
      yield connection
    ensure
      connection&.close
    end

    # Compares the configured values first, then looks for the source session (marked with a random
    # application_name) from the target session.
    def ensure_different_databases!(source, target, same_params:)
      raise ConfigurationError, "the source and the target are the same database" if same_params

      marker = "#{APPLICATION_NAME}:source:#{SecureRandom.hex(8)}"
      found = DatabaseError.guard(phase: "database check") do
        source.exec_params("SELECT set_config('application_name', $1, false)", [marker])
        target.exec_params(
          "SELECT 1 FROM pg_stat_activity WHERE pid = $1 AND application_name = $2 AND datname = current_database()",
          [source.backend_pid, marker]
        ).ntuples.positive?
      end
      raise ConfigurationError, "the source and the target are the same database" if found
    end

    # PG.connect parameters from the Active Record configuration (used when DATABASE_URL is not set).
    def params_from_active_record
      return nil unless defined?(::ActiveRecord::Base)

      config = ::ActiveRecord::Base.connection_db_config.configuration_hash
      return config[:url] if config[:url]

      known = PG::Connection.conndefaults_hash.keys.map(&:to_sym)
      renamed = { database: :dbname, username: :user }
      config.each_with_object({}) do |(key, value), params|
        name = renamed.fetch(key.to_sym, key.to_sym)
        params[name] = value if known.include?(name) && !value.nil?
      end
    end
  end
end
