# frozen_string_literal: true

require "rake"

RSpec.describe RailsMaskedReplica::Tasks, :db do
  let(:out) { StringIO.new }

  before do
    source.exec(<<~SQL)
      CREATE TABLE notes (id bigint PRIMARY KEY, body text, meta jsonb);
      COMMENT ON TABLE notes IS '[replica:sync]';
      COMMENT ON COLUMN notes.id IS '[replica:public]';
      COMMENT ON COLUMN notes.meta IS '[replica:keys(lang)]';
    SQL
  end

  it "lint prints the problems and fails while a column is untagged" do
    expect(described_class.lint(out: out)).to eq(1)
    expect(out.string).to eq("notes.body: has no [replica:...] tag\n1 tag problem(s).\n")

    source.exec("COMMENT ON COLUMN notes.body IS '[replica:exclude]'")
    expect(described_class.lint(out: StringIO.new)).to eq(0)
  end

  it "plan prints the columns that would be copied" do
    expect(described_class.plan(out: out)).to eq(0)
    expect(out.string).to eq(<<~TEXT)
      notes
        id: public -> bigint
        meta: keys(lang) -> jsonb
      1 table(s) synced, 1 tag problem(s).
    TEXT
  end

  it "sync prints the summary and its exit status" do
    expect(described_class.sync(out: out)).to eq(0)
    expect(out.string).to start_with("status=succeeded synced=1 failed=0 dropped=0 problems=1")

    RailsMaskedReplica.config.hmac_key = nil
    source.exec("COMMENT ON COLUMN notes.body IS '[replica:hash]'")
    expect(described_class.sync(out: StringIO.new)).to eq(1)
  end

  it "freshness exits 1 until a sync has run" do
    expect(described_class.freshness(max_age: 60, out: StringIO.new)).to eq(1)
    described_class.sync(out: StringIO.new)
    expect(described_class.freshness(max_age: 60, out: out)).to eq(0)
    expect(out.string).to eq("fresh (max_age=60s)\n")
  end

  it "draft prints migration lines" do
    expect(described_class.draft(tables: ["notes"], out: out)).to eq(0)
    expect(out.string).to include("change_column_comment :notes, :body, from: nil, to: replica_tag(:exclude)")
  end

  it "splits list arguments" do
    expect(described_class.list(" a, b ,,c ")).to eq(%w[a b c])
    expect(described_class.list(nil)).to be_nil
  end

  it "defines the rake tasks without Rails" do
    app = Rake::Application.new
    Rake.with_application(app) { load File.expand_path("../lib/tasks/rails_masked_replica.rake", __dir__) }

    names = app.tasks.map(&:name)
    expect(names).to include("rails_masked_replica:sync", "rails_masked_replica:lint", "rails_masked_replica:plan",
                             "rails_masked_replica:freshness", "rails_masked_replica:draft")
    expect(app["rails_masked_replica:sync"].prerequisites).to be_empty
  end

  it "lets the tasks after a successful one run, and exits with the status of a failed one" do
    app = Rake::Application.new
    Rake.with_application(app) { load File.expand_path("../lib/tasks/rails_masked_replica.rake", __dir__) }

    expect { app["rails_masked_replica:plan"].invoke }.to output(/1 table\(s\) synced/).to_stdout
    expect { app["rails_masked_replica:lint"].invoke }
      .to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
      .and output(/notes.body/).to_stdout
  end
end
