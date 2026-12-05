# frozen_string_literal: true

module RailsMaskedReplica
  # Adds the rake tasks and replica_tag in migrations, and lets the sync read the source from the
  # Active Record configuration when DATABASE_URL is not set (for example in development).
  class Railtie < ::Rails::Railtie
    rake_tasks do
      load File.expand_path("../tasks/rails_masked_replica.rake", __dir__)
    end

    initializer "rails_masked_replica.migration_helpers" do
      ActiveSupport.on_load(:active_record) { ActiveRecord::Migration.include(RailsMaskedReplica::MigrationHelpers) }
    end

    initializer "rails_masked_replica.source_fallback" do
      RailsMaskedReplica.config.source_fallback ||= -> { Connections.params_from_active_record }
    end
  end
end
