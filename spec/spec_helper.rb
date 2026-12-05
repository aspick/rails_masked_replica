# frozen_string_literal: true

require "logger"
require "openssl"
require "stringio"
require "rails_masked_replica"
require "rails_masked_replica/tasks"

# Integration specs need two databases on a PostgreSQL server you can create schemas in:
#   createdb -E UTF8 -T template0 rails_masked_replica_source_test
#   createdb -E UTF8 -T template0 rails_masked_replica_target_test
module DatabaseHelpers
  SOURCE_URL = ENV.fetch("SOURCE_DATABASE_URL", "postgres:///rails_masked_replica_source_test")
  TARGET_URL = ENV.fetch("TARGET_DATABASE_URL", "postgres:///rails_masked_replica_target_test")
  HMAC_KEY = "k" * 32

  def source
    @source ||= quiet(PG.connect(SOURCE_URL))
  end

  def target
    @target ||= quiet(PG.connect(TARGET_URL))
  end

  def log
    @log ||= StringIO.new
  end

  def reset_databases!
    [source, target].each do |connection|
      connection.exec("DROP SCHEMA IF EXISTS public CASCADE")
      connection.exec("CREATE SCHEMA public")
      connection.exec("DROP SCHEMA IF EXISTS analytics CASCADE")
    end
    source.exec("CREATE EXTENSION IF NOT EXISTS ltree")
  end

  def configure_replica!
    RailsMaskedReplica.reset_config!
    RailsMaskedReplica.configure do |config|
      config.source_url = SOURCE_URL
      config.target_url = TARGET_URL
      config.hmac_key = HMAC_KEY
      config.logger = Logger.new(log)
    end
  end

  def close_connections
    @source&.close
    @target&.close
    @source = nil
    @target = nil
  end

  def only(items)
    expect(items.size).to eq(1)
    items.first
  end

  def hmac(value)
    OpenSSL::HMAC.hexdigest("SHA256", HMAC_KEY, value)
  end

  def target_rows(sql)
    target.exec(sql).to_a
  end

  def target_columns(table)
    target.exec_params(<<~SQL, [table]).to_a.to_h { |row| [row["column_name"], row["type"]] }
      SELECT a.attname AS column_name, format_type(a.atttypid, a.atttypmod) AS type
      FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'public' AND c.relname = $1 AND a.attnum > 0 AND NOT a.attisdropped
      ORDER BY a.attnum
    SQL
  end

  def target_table?(name, schema: "public")
    target.exec_params(
      "SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = $1 AND c.relname = $2",
      [schema, name]
    ).ntuples.positive?
  end

  private

  def quiet(connection)
    connection.exec(RailsMaskedReplica::Connections::SESSION_SETTINGS)
    connection
  end
end

RSpec.configure do |config|
  config.include DatabaseHelpers
  config.example_status_persistence_file_path = ".rspec_status"
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }

  config.before(:each, :db) do
    reset_databases!
    configure_replica!
  end

  config.after(:each, :db) { close_connections }
end
