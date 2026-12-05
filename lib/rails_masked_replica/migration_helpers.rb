# frozen_string_literal: true

module RailsMaskedReplica
  # Included into ActiveRecord::Migration by the Railtie, so that migrations write tags without
  # spelling them out:
  #
  #   add_column :events, :memo, :text, comment: replica_tag(:exclude)
  #   change_column_comment :api_requests, :metadata, from: nil, to: replica_tag(:keys, :status, :duration_ms)
  module MigrationHelpers
    # See RailsMaskedReplica.tag.
    def replica_tag(name, *keys)
      RailsMaskedReplica.tag(name, *keys)
    end
  end
end
