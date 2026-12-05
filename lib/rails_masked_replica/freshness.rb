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
      staleness = Connections.with_target(config) do |target|
        DatabaseError.guard(phase: "freshness check") { StatusStore.new(target, config).staleness(seconds) }
      end
      return unknown(seconds, "no table has been synced yet") if staleness.empty?

      Result.new(max_age: seconds, stale_tables: staleness.select { |_, stale| stale }.keys)
    rescue Error => e
      unknown(seconds, e.message)
    end

    def unknown(seconds, error)
      Result.new(max_age: seconds, stale_tables: [], error: error)
    end
  end
end
