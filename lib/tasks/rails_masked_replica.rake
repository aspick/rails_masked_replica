# frozen_string_literal: true

require "rails_masked_replica"
require "rails_masked_replica/tasks"

namespace :rails_masked_replica do
  # Railtie tasks are loaded before Rails defines :environment; rake resolves it when the task runs.
  prerequisites = defined?(Rails) ? [:environment] : []

  desc "Copy every [replica:sync] table from the source to the target, masked by the column tags"
  task sync: prerequisites do
    exit(RailsMaskedReplica::Tasks.sync)
  end

  desc "Report tag problems (untagged columns of synced tables, unknown or malformed tags); exits 1 if any"
  task lint: prerequisites do
    exit(RailsMaskedReplica::Tasks.lint)
  end

  desc "Show which tables and columns would be copied, and how"
  task plan: prerequisites do
    exit(RailsMaskedReplica::Tasks.plan)
  end

  desc "Exit 1 if a copy on the target is older than MAX_AGE seconds (or nothing was synced yet)"
  task freshness: prerequisites do
    max_age = ENV.fetch("MAX_AGE") { abort "Set MAX_AGE to the allowed age in seconds, e.g. MAX_AGE=10800" }
    exit(RailsMaskedReplica::Tasks.freshness(max_age: Integer(max_age)))
  end

  desc "Print migration lines that tag every untagged table and column (TABLES=a,b to limit)"
  task draft: prerequisites do
    exit(RailsMaskedReplica::Tasks.draft(tables: RailsMaskedReplica::Tasks.list(ENV.fetch("TABLES", nil))))
  end
end
