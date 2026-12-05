# frozen_string_literal: true

RSpec.describe RailsMaskedReplica::Plan, :db do
  def plan
    RailsMaskedReplica.plan(source)
  end

  def problem_codes
    plan.problems.map { |problem| [problem.table, problem.column, problem.code, problem.blocking] }
  end

  it "leaves untagged tables out without reporting their columns" do
    source.exec("CREATE TABLE notes (id bigint PRIMARY KEY, body text)")

    expect(plan.tables).to be_empty
    expect(plan.problems).to be_empty
  end

  it "decides the mode and the target type of each column" do
    source.exec(<<~SQL)
      CREATE TYPE mood AS ENUM ('ok', 'bad');
      CREATE TABLE accounts (
        id bigint PRIMARY KEY, email text, plan varchar(20), nickname text, tags bigint[],
        path ltree, mood mood, settings jsonb, created_at timestamp(6)
      );
      COMMENT ON TABLE accounts IS 'Accounts [replica:sync]';
      COMMENT ON COLUMN accounts.id IS '[replica:public]';
      COMMENT ON COLUMN accounts.email IS 'Email [replica:hash]';
      COMMENT ON COLUMN accounts.plan IS 'Plan [replica:public]';
      COMMENT ON COLUMN accounts.nickname IS '[replica:exclude]';
      COMMENT ON COLUMN accounts.tags IS '[replica:public]';
      COMMENT ON COLUMN accounts.path IS '[replica:public]';
      COMMENT ON COLUMN accounts.mood IS '[replica:public]';
      COMMENT ON COLUMN accounts.settings IS '[replica:keys(theme,locale)]';
      COMMENT ON COLUMN accounts.created_at IS '[replica:public]';
    SQL

    table = only(plan.tables)
    columns = table.columns.to_h { |column| [column.name, [column.mode, column.target_type]] }

    expect(table.description).to eq("Accounts")
    expect(table.primary_key).to eq(["id"])
    expect(columns).to eq(
      "id" => [:public, "bigint"],
      "email" => [:hash, "text"],
      "plan" => [:public, "character varying(20)"],
      "tags" => [:public, "bigint[]"],
      "path" => [:public, "text"],
      "mood" => [:public, "text"],
      "settings" => [:keys, "jsonb"],
      "created_at" => [:public, "timestamp(6) without time zone"]
    )
    expect(table.columns.find { |column| column.name == "settings" }.keys).to eq(%w[theme locale])
    expect(plan.problems).to be_empty
    expect(plan).to be_uses_hash
  end

  it "leaves out and reports the columns of a synced table without a valid tag" do
    source.exec(<<~SQL)
      CREATE TABLE accounts (id bigint PRIMARY KEY, a text, b text, c text, d text, e integer, f text, g text);
      COMMENT ON TABLE accounts IS '[replica:sync]';
      COMMENT ON COLUMN accounts.id IS '[replica:public]';
      COMMENT ON COLUMN accounts.b IS '[replica:pubilc]';
      COMMENT ON COLUMN accounts.c IS '[replica:public] [replica:hash]';
      COMMENT ON COLUMN accounts.d IS '[replica: public]';
      COMMENT ON COLUMN accounts.e IS '[replica:keys(x)]';
      COMMENT ON COLUMN accounts.f IS '[replica:public(x)]';
      COMMENT ON COLUMN accounts.g IS '[replica:sync]';
    SQL

    expect(only(plan.tables).columns.map(&:name)).to eq(["id"])
    expect(problem_codes).to contain_exactly(
      ["accounts", "a", :untagged, false],
      ["accounts", "b", :unknown_tag, false],
      ["accounts", "c", :multiple_tags, false],
      ["accounts", "d", :malformed_tag, false],
      ["accounts", "e", :keys_on_non_json, false],
      ["accounts", "f", :invalid_arguments, false],
      ["accounts", "g", :table_tag_on_column, false]
    )
  end

  it "reports broken column tags in tables that are not synced, but not missing ones" do
    source.exec(<<~SQL)
      CREATE TABLE drafts (id bigint PRIMARY KEY, a text, b text);
      COMMENT ON COLUMN drafts.a IS '[replica:pubilc]';
    SQL

    expect(plan.tables).to be_empty
    expect(problem_codes).to eq([["drafts", "a", :unknown_tag, false]])
  end

  it "keeps a table out when its own tag is broken" do
    source.exec(<<~SQL)
      CREATE TABLE a (id bigint PRIMARY KEY); COMMENT ON TABLE a IS '[replica:snyc]';
      CREATE TABLE b (id bigint PRIMARY KEY); COMMENT ON TABLE b IS '[replica:public]';
      CREATE TABLE c (id bigint PRIMARY KEY); COMMENT ON TABLE c IS '[replica:sync] [replica:sync]';
      CREATE TABLE d (id bigint PRIMARY KEY); COMMENT ON TABLE d IS '[replica:sync';
      COMMENT ON COLUMN a.id IS '[replica:public]';
      COMMENT ON COLUMN b.id IS '[replica:public]';
      COMMENT ON COLUMN c.id IS '[replica:public]';
      COMMENT ON COLUMN d.id IS '[replica:public]';
    SQL

    expect(plan.tables).to be_empty
    expect(problem_codes).to contain_exactly(
      ["a", nil, :unknown_tag, true],
      ["b", nil, :column_tag_on_table, true],
      ["c", nil, :multiple_tags, true],
      ["d", nil, :malformed_tag, true]
    )
  end

  it "keeps a table out when its primary key is missing or not public" do
    source.exec(<<~SQL)
      CREATE TABLE logs (id bigint, body text);
      COMMENT ON TABLE logs IS '[replica:sync]';
      COMMENT ON COLUMN logs.id IS '[replica:public]';
      COMMENT ON COLUMN logs.body IS '[replica:public]';
      CREATE TABLE people (id bigint PRIMARY KEY, name text);
      COMMENT ON TABLE people IS '[replica:sync]';
      COMMENT ON COLUMN people.id IS '[replica:hash]';
      COMMENT ON COLUMN people.name IS '[replica:public]';
    SQL

    expect(plan.tables).to be_empty
    expect(problem_codes).to contain_exactly(
      ["logs", nil, :no_primary_key, true],
      ["people", nil, :primary_key_not_public, true]
    )
  end

  it "keeps out a table named like a bookkeeping table" do
    source.exec(<<~SQL)
      CREATE TABLE _sync_status (id bigint PRIMARY KEY);
      COMMENT ON TABLE _sync_status IS '[replica:sync]';
      COMMENT ON COLUMN _sync_status.id IS '[replica:public]';
    SQL

    expect(plan.tables).to be_empty
    expect(problem_codes).to eq([["_sync_status", nil, :reserved_name, true]])
  end

  it "keeps out a table named like the working table or primary key of another synced table" do
    # The primary key of orders is named orders_key on the source, so a table orders_pkey can exist there.
    %w[orders orders_new orders_pkey].each do |name|
      source.exec(<<~SQL)
        CREATE TABLE #{name} (id bigint, CONSTRAINT #{name}_key PRIMARY KEY (id));
        COMMENT ON TABLE #{name} IS '[replica:sync]';
        COMMENT ON COLUMN #{name}.id IS '[replica:public]';
      SQL
    end

    expect(plan.tables.map(&:name)).to eq(["orders"])
    expect(problem_codes).to contain_exactly(
      ["orders_new", nil, :name_conflict, true],
      ["orders_pkey", nil, :name_conflict, true]
    )
  end

  it "keeps the column order of a composite primary key" do
    source.exec(<<~SQL)
      CREATE TABLE memberships (id bigint, tenant_id bigint, PRIMARY KEY (tenant_id, id));
      COMMENT ON TABLE memberships IS '[replica:sync]';
      COMMENT ON COLUMN memberships.id IS '[replica:public]';
      COMMENT ON COLUMN memberships.tenant_id IS '[replica:public]';
    SQL

    expect(only(plan.tables).primary_key).to eq(%w[tenant_id id])
  end

  it "uses the configured prefix" do
    RailsMaskedReplica.config.tag_prefix = "analytics"
    source.exec(<<~SQL)
      CREATE TABLE notes (id bigint PRIMARY KEY, body text);
      COMMENT ON TABLE notes IS '[analytics:sync]';
      COMMENT ON COLUMN notes.id IS '[analytics:public]';
      COMMENT ON COLUMN notes.body IS '[replica:public]';
    SQL

    expect(only(plan.tables).columns.map(&:name)).to eq(["id"])
    expect(problem_codes).to eq([["notes", "body", :untagged, false]])
  end

  it "is what lint reports" do
    source.exec(<<~SQL)
      CREATE TABLE notes (id bigint PRIMARY KEY, body text);
      COMMENT ON TABLE notes IS '[replica:sync]';
      COMMENT ON COLUMN notes.id IS '[replica:public]';
    SQL

    expect(RailsMaskedReplica.lint(source).map(&:to_s)).to eq(["notes.body: has no [replica:...] tag"])
  end
end
