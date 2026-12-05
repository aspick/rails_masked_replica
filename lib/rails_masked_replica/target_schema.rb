# frozen_string_literal: true

module RailsMaskedReplica
  # Statements on the target schema: qualified names, dropping tables, and transactions that replace
  # tables readers may be using.
  class TargetSchema
    def initialize(connection, config)
      @connection = connection
      @schema = config.target_schema
      @lock_timeout = config.lock_timeout
    end

    def name(table)
      Identifiers.qualified(@schema, table)
    end

    def drop(*tables)
      return if tables.empty?

      @connection.exec("DROP TABLE IF EXISTS #{tables.map { |table| name(table) }.join(", ")}")
    end

    # A DROP or RENAME waits for every reader of the table, and every later query waits behind it.
    # lock_timeout bounds that wait; the transaction fails instead and the old table stays.
    def replacing
      @connection.transaction do |connection|
        connection.exec("SET LOCAL lock_timeout = #{connection.escape_literal(@lock_timeout)}")
        yield connection
      end
    end
  end
end
