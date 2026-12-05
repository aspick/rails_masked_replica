# frozen_string_literal: true

module RailsMaskedReplica
  class Error < StandardError; end

  # Raised when the configuration cannot be used safely (missing target, same database, weak HMAC key).
  class ConfigurationError < Error; end

  # A database error reduced to the step, the table, the error class and the SQLSTATE.
  #
  # PostgreSQL error messages can quote row values (for example "Key (email)=(...) already exists"),
  # so the original message, the connection details and the original exception (cause) are dropped.
  class DatabaseError < Error
    def self.from(error, phase:, table: nil)
      sqlstate = error.result&.error_field(PG::PG_DIAG_SQLSTATE) if error.respond_to?(:result)
      details = [error.class.name, ("SQLSTATE #{sqlstate}" if sqlstate)].compact.join(", ")
      new(["#{phase} failed", ("on #{table}" if table), "(#{details})"].compact.join(" "))
    end

    # Runs the block and raises a DatabaseError, without the original as its cause, for any PG::Error.
    def self.guard(phase:, table: nil)
      yield
    rescue PG::Error => e
      raise from(e, phase: phase, table: table), cause: nil
    end
  end
end
