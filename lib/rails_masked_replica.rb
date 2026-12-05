# frozen_string_literal: true

require "pg"

require_relative "rails_masked_replica/version"
require_relative "rails_masked_replica/errors"
require_relative "rails_masked_replica/configuration"
require_relative "rails_masked_replica/identifiers"
require_relative "rails_masked_replica/tags"
require_relative "rails_masked_replica/catalog"
require_relative "rails_masked_replica/plan"
require_relative "rails_masked_replica/connections"
require_relative "rails_masked_replica/report"
require_relative "rails_masked_replica/target_schema"
require_relative "rails_masked_replica/status_store"
require_relative "rails_masked_replica/table_copier"
require_relative "rails_masked_replica/syncer"
require_relative "rails_masked_replica/freshness"
require_relative "rails_masked_replica/draft"
require_relative "rails_masked_replica/migration_helpers"

# Copies a PostgreSQL database into another one, masked column by column with tags in the column comments.
module RailsMaskedReplica
  class << self
    def config
      @config ||= Configuration.new
    end

    def configure
      yield config
    end

    def reset_config!
      @config = Configuration.new
    end

    # A tag with the configured prefix, for comments: tag(:public) is "[replica:public]" and
    # tag(:keys, :a, :b) is "[replica:keys(a,b)]". Raises ArgumentError for a tag the sync would not read
    # as given (an unknown name, keys on another tag, an empty key or one with a comma or brackets).
    # In migrations, the Railtie makes this replica_tag(...).
    def tag(name, *keys)
      Plan.build_tag(name, keys, prefix: config.tag_prefix)
    end

    # Copies every tagged table from the source to the target. Returns a Report (never raises for a failed run).
    def sync
      Syncer.new(config).run
    end

    # What would be copied, read from the comments of the database behind connection (a PG::Connection).
    def plan(connection)
      Plan.read(connection, config)
    end

    # Tag problems: untagged columns of synced tables, unknown or malformed tags, primary keys that are not public.
    # Run it in CI against a database loaded from the schema (the comments are part of the schema).
    def lint(connection)
      plan(connection).problems
    end

    # Whether the copies on the target are younger than max_age (seconds). Returns a Freshness::Result.
    def freshness(max_age:)
      Freshness.check(config, max_age: max_age)
    end

    # Migration lines that tag every table and column without a valid tag (fail-closed defaults).
    def draft(connection, tables: nil)
      Draft.new(Catalog.new(connection, schema: config.source_schema).tables,
                prefix: config.tag_prefix, tables: tables).to_s
    end
  end
end

require_relative "rails_masked_replica/railtie" if defined?(Rails::Railtie)
