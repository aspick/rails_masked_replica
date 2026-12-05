# frozen_string_literal: true

module RailsMaskedReplica
  # The bodies of the rake tasks. Each returns the exit status, so the tasks stay thin and testable.
  module Tasks
    module_function

    def sync(out: $stdout)
      report = RailsMaskedReplica.sync
      out.puts(report.summary)
      report.status == :failed ? 1 : 0
    end

    def lint(out: $stdout)
      problems = with_source_connection { |connection| RailsMaskedReplica.lint(connection) }
      if problems.empty?
        out.puts("No tag problems.")
        return 0
      end

      problems.each { |problem| out.puts(problem.to_s) }
      out.puts("#{problems.size} tag problem(s).")
      1
    end

    def plan(out: $stdout)
      plan = with_source_connection { |connection| RailsMaskedReplica.plan(connection) }
      plan.tables.each do |table|
        out.puts(table.name)
        table.columns.each do |column|
          detail = column.keys? ? "keys(#{column.keys.join(",")})" : column.mode.to_s
          out.puts("  #{column.name}: #{detail} -> #{column.target_type}")
        end
      end
      out.puts("#{plan.tables.size} table(s) synced, #{plan.problems.size} tag problem(s).")
      0
    end

    def freshness(max_age:, out: $stdout)
      result = RailsMaskedReplica.freshness(max_age: max_age)
      out.puts(result.summary)
      result.fresh? ? 0 : 1
    end

    def draft(tables: nil, out: $stdout)
      out.puts(with_source_connection { |connection| RailsMaskedReplica.draft(connection, tables: tables) })
      0
    end

    # In a Rails app without an explicit source_url, the Active Record connection (the test database in CI);
    # otherwise the configured source.
    def with_source_connection(&)
      if RailsMaskedReplica.config.source_url.nil? && defined?(::ActiveRecord::Base)
        ::ActiveRecord::Base.connection_pool.with_connection { |connection| yield connection.raw_connection }
      else
        Connections.with_source(RailsMaskedReplica.config, &)
      end
    end

    def list(value)
      return nil if value.nil?

      value.split(",").map(&:strip).reject(&:empty?)
    end
  end
end
