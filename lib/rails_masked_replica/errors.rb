# frozen_string_literal: true

module RailsMaskedReplica
  class Error < StandardError; end

  # Raised when the configuration cannot be used safely (missing target, same database, weak HMAC key).
  class ConfigurationError < Error; end

  # A database error with everything but the SQLSTATE stripped.
  #
  # PostgreSQL error messages can quote row values (for example "Key (email)=(...) already exists"),
  # so the original message, the connection details and the original exception (cause) are dropped.
  class DatabaseError < Error
    attr_reader :sqlstate, :phase, :table

    def self.from(error, phase:, table: nil)
      new(sqlstate: sqlstate_of(error), error_class: error.class.name, phase: phase, table: table)
    end

    def self.sqlstate_of(error)
      return nil unless error.respond_to?(:result) && error.result

      error.result.error_field(PG::PG_DIAG_SQLSTATE)
    rescue StandardError
      nil
    end

    def initialize(sqlstate:, error_class:, phase:, table: nil)
      @sqlstate = sqlstate
      @phase = phase
      @table = table
      super(
        [
          "#{phase} failed",
          ("on #{table}" if table),
          "(#{error_class}#{", SQLSTATE #{sqlstate}" if sqlstate})"
        ].compact.join(" ")
      )
    end
  end
end
