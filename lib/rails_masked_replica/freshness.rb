# frozen_string_literal: true

module RailsMaskedReplica
  # Tells whether the copies on the target are recent enough.
  #
  # A sync that is never started (a scheduler skipping runs) cannot report itself, so call this from
  # something that runs independently of the sync, and send the alert from there.
  module Freshness
    Result = Struct.new(:max_age, :stale_tables, :error, keyword_init: true) do
      def fresh?
        error.nil? && stale_tables.empty?
      end

      def summary
        return "unknown: #{error}" if error
        return "fresh (max_age=#{max_age}s)" if fresh?

        "stale (max_age=#{max_age}s): #{stale_tables.join(", ")}"
      end
    end

    module_function

    # max_age: seconds (an ActiveSupport::Duration works too).
    def check(config, max_age:)
      seconds = max_age.to_i
      Connections.with_target(config) do |target|
        rows = target.exec_params(<<~SQL, [seconds]).to_a
          SELECT table_name
          FROM #{Identifiers.qualified(config.target_schema, config.status_table)}
          WHERE data_as_of IS NULL OR data_as_of < now() - make_interval(secs => $1)
          UNION ALL
          SELECT NULL WHERE NOT EXISTS (
            SELECT 1 FROM #{Identifiers.qualified(config.target_schema, config.status_table)}
          )
          ORDER BY 1
        SQL
        if rows.any? { |row| row["table_name"].nil? }
          Result.new(max_age: seconds, stale_tables: [], error: "no table has been synced yet")
        else
          Result.new(max_age: seconds, stale_tables: rows.map { |row| row["table_name"] })
        end
      end
    rescue Error => e
      Result.new(max_age: seconds, stale_tables: [], error: e.message)
    rescue PG::Error => e
      Result.new(max_age: seconds, stale_tables: [], error: DatabaseError.from(e, phase: "freshness check").message)
    end
  end
end
