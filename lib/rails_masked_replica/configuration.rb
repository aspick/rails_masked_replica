# frozen_string_literal: true

require "digest"
require "logger"

module RailsMaskedReplica
  class Configuration
    SOURCE_URL_ENV = "DATABASE_URL"
    TARGET_URL_ENV = "ANALYTICS_DATABASE_URL"
    HMAC_KEY_ENV = "REPLICA_HMAC_KEY"
    MIN_HMAC_KEY_BYTES = 32

    # Connection to copy from. A URL string or a hash of PG.connect parameters.
    # Defaults to ENV["DATABASE_URL"], then to the Active Record configuration when Rails is loaded.
    attr_accessor :source_url

    # Connection to copy to. Defaults to ENV["ANALYTICS_DATABASE_URL"].
    attr_accessor :target_url

    # Secret for the HMAC of [<prefix>:hash] columns. Defaults to ENV["REPLICA_HMAC_KEY"].
    attr_accessor :hmac_key

    # The tags look like "[replica:public]". Change the prefix to "[<prefix>:public]".
    attr_accessor :tag_prefix

    attr_accessor :source_schema, :target_schema

    # Bookkeeping tables written to the target schema.
    attr_accessor :status_table, :runs_table

    # How long the swap of a table may wait for readers of the old table (a PostgreSQL interval).
    attr_accessor :lock_timeout

    # How long one attempt to connect may take (whole seconds; 0 waits forever).
    attr_accessor :connect_timeout

    # Seconds to wait before each new attempt when a database gave no answer within connect_timeout.
    # One attempt more than there are waits; [] never tries again. Other failures are never tried again.
    attr_accessor :connect_retry_waits

    # Key of the advisory lock taken on the target so that two runs never overlap.
    attr_writer :advisory_lock_key

    attr_accessor :logger

    # Called with the Report after every run that was not skipped.
    attr_accessor :on_complete

    # Called with the Report when a run failed or a table could not be copied.
    attr_accessor :on_failure

    # Returns source connection parameters when neither source_url nor DATABASE_URL is set (set by the Railtie).
    attr_accessor :source_fallback

    def initialize
      @tag_prefix = "replica"
      @source_schema = "public"
      @target_schema = "public"
      @status_table = "_sync_status"
      @runs_table = "_sync_runs"
      @lock_timeout = "5s"
      @connect_timeout = 10
      @connect_retry_waits = [5, 15]
      @logger = Logger.new($stdout, progname: "rails_masked_replica")
    end

    def source_params
      present(source_url) || present(ENV.fetch(SOURCE_URL_ENV, nil)) || source_fallback&.call
    end

    def target_params
      present(target_url) || present(ENV.fetch(TARGET_URL_ENV, nil))
    end

    # The HMAC key for hashed columns. Raises ConfigurationError when it is missing or too short.
    def verified_hmac_key
      key = present(hmac_key) || present(ENV.fetch(HMAC_KEY_ENV, nil))
      return key if key && key.bytesize >= MIN_HMAC_KEY_BYTES

      raise ConfigurationError,
            "columns tagged hash need an HMAC key of at least #{MIN_HMAC_KEY_BYTES} bytes (#{HMAC_KEY_ENV})"
    end

    # Names a synced table cannot have, because the sync keeps its own records under them.
    def bookkeeping_tables
      [status_table, runs_table]
    end

    def advisory_lock_key
      @advisory_lock_key || Digest::SHA256.digest("rails_masked_replica:#{target_schema}").unpack1("q>")
    end

    private

    def present(value)
      return nil if value.nil?
      return nil if value.respond_to?(:empty?) && value.empty?
      return nil if value.is_a?(String) && value.strip.empty?

      value
    end
  end
end
