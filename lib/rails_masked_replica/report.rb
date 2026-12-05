# frozen_string_literal: true

module RailsMaskedReplica
  # The outcome of one run. It holds counts, durations, table and column names and SQLSTATEs, never row values.
  class Report
    TableResult = Struct.new(:name, :status, :rows, :previous_rows, :duration_ms, :error, keyword_init: true) do
      def synced?
        status == :synced
      end
    end

    # status: :running, :succeeded, :failed or :skipped (another run holds the lock).
    # data_as_of: the time of the source snapshot, as PostgreSQL text in UTC ("2026-01-02 03:04:05.678901+00").
    attr_reader :status, :error, :started_at, :finished_at, :tables, :dropped_tables, :problems
    attr_accessor :data_as_of

    def initialize
      @status = :running
      @tables = []
      @dropped_tables = []
      @problems = []
      @started_at = Time.now
    end

    def synced_tables
      tables.select(&:synced?)
    end

    def failed_tables
      tables.reject(&:synced?)
    end

    # Problems that kept a whole table out of the copy.
    def blocking_problems
      problems.select(&:blocking)
    end

    # A run fails when a table could not be copied or a tagged table could not be synced at all.
    def finish!
      @finished_at = Time.now
      @status = failed_tables.empty? && blocking_problems.empty? ? :succeeded : :failed
    end

    def fail!(error)
      @error = error
      @finished_at = Time.now
      @status = :failed
    end

    def skip!
      @finished_at = Time.now
      @status = :skipped
    end

    def failed?
      status == :failed
    end

    def success?
      status == :succeeded
    end

    def skipped?
      status == :skipped
    end

    def duration_ms
      finished_at && ((finished_at - started_at) * 1000).round
    end

    def summary
      parts = [
        "status=#{status}",
        "synced=#{synced_tables.size}",
        "failed=#{failed_tables.size}",
        "dropped=#{dropped_tables.size}",
        "problems=#{problems.size}"
      ]
      parts << "duration_ms=#{duration_ms}" if duration_ms
      parts << "error=#{error.inspect}" if error
      parts.join(" ")
    end
  end
end
