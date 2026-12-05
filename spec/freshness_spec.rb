# frozen_string_literal: true

RSpec.describe "RailsMaskedReplica.freshness", :db do
  before do
    source.exec(<<~SQL)
      CREATE TABLE notes (id bigint PRIMARY KEY);
      COMMENT ON TABLE notes IS '[replica:sync]';
      COMMENT ON COLUMN notes.id IS '[replica:public]';
      CREATE TABLE tags (id bigint PRIMARY KEY);
      COMMENT ON TABLE tags IS '[replica:sync]';
      COMMENT ON COLUMN tags.id IS '[replica:public]';
    SQL
  end

  it "is fresh right after a sync" do
    RailsMaskedReplica.sync

    result = RailsMaskedReplica.freshness(max_age: 3600)

    expect(result).to be_fresh
    expect(result.summary).to eq("fresh (max_age=3600s)")
  end

  it "lists the tables whose copy is older than max_age" do
    RailsMaskedReplica.sync
    target.exec("UPDATE _sync_status SET data_as_of = now() - interval '2 hours' WHERE table_name = 'tags'")

    result = RailsMaskedReplica.freshness(max_age: 3600)

    expect(result).not_to be_fresh
    expect(result.stale_tables).to eq(["tags"])
  end

  it "counts a table that never finished a copy as stale" do
    RailsMaskedReplica.sync
    target.exec("UPDATE _sync_status SET data_as_of = NULL WHERE table_name = 'notes'")

    expect(RailsMaskedReplica.freshness(max_age: 3600).stale_tables).to eq(["notes"])
  end

  it "is not fresh before the first sync" do
    result = RailsMaskedReplica.freshness(max_age: 3600)

    expect(result).not_to be_fresh
    expect(result.error).to match(/\Afreshness check failed \(PG::UndefinedTable, SQLSTATE 42P01\)\z/)
  end

  it "is not fresh when the status table is empty" do
    RailsMaskedReplica.sync
    target.exec("DELETE FROM _sync_status")

    expect(RailsMaskedReplica.freshness(max_age: 3600).error).to eq("no table has been synced yet")
  end

  it "is not fresh when the target cannot be reached, without naming it" do
    RailsMaskedReplica.config.target_url = "postgres://someone:hunter2@127.0.0.1:1/nowhere"

    result = RailsMaskedReplica.freshness(max_age: 3600)

    expect(result.summary).to eq("unknown: could not connect to the target database (PG::ConnectionBad)")
  end
end
