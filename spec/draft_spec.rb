# frozen_string_literal: true

RSpec.describe "RailsMaskedReplica.draft", :db do
  it "tags every untagged table and column, public for the primary key and exclude for the rest" do
    source.exec(<<~SQL)
      CREATE TABLE accounts (id bigint PRIMARY KEY, email text, plan text, note text);
      COMMENT ON TABLE accounts IS 'Accounts';
      COMMENT ON COLUMN accounts.email IS 'Login "email"';
      COMMENT ON COLUMN accounts.plan IS 'Plan [replica:public]';
      COMMENT ON COLUMN accounts.note IS 'Note [replica:pubilc]';
      CREATE TABLE schema_migrations (version text PRIMARY KEY);
    SQL

    draft = RailsMaskedReplica.draft(source)

    expect(draft.lines.grep_v(/\A#/).join).to eq(<<~'RUBY')

      change_table_comment :accounts, from: "Accounts", to: "Accounts [replica:sync]"
      change_column_comment :accounts, :id, from: nil, to: "[replica:public]"
      change_column_comment :accounts, :email, from: "Login \"email\"", to: "Login \"email\" [replica:exclude]"
      change_column_comment :accounts, :note, from: "Note [replica:pubilc]", to: "Note [replica:exclude]"
    RUBY
  end

  it "leaves out what is already tagged and the tables not asked for" do
    source.exec(<<~SQL)
      CREATE TABLE done (id bigint PRIMARY KEY);
      COMMENT ON TABLE done IS '[replica:sync]';
      COMMENT ON COLUMN done.id IS '[replica:public]';
      CREATE TABLE skipped (id bigint PRIMARY KEY);
      CREATE TABLE wanted (id bigint PRIMARY KEY);
    SQL

    draft = RailsMaskedReplica.draft(source, tables: %w[done wanted])

    expect(draft).to include("# wanted")
    expect(draft).not_to include("# done", "# skipped")
  end

  it "tags a primary key public even when it has another valid tag" do
    source.exec(<<~SQL)
      CREATE TABLE notes (id bigint PRIMARY KEY);
      COMMENT ON TABLE notes IS '[replica:sync]';
      COMMENT ON COLUMN notes.id IS 'Id [replica:exclude]';
    SQL

    expect(RailsMaskedReplica.draft(source))
      .to include('change_column_comment :notes, :id, from: "Id [replica:exclude]", to: "Id [replica:public]"')
  end

  it "names the tables asked for that do not exist" do
    source.exec("CREATE TABLE users (id bigint PRIMARY KEY)")

    expect(RailsMaskedReplica.draft(source, tables: %w[user users])).to eq("# No such table: user\n")
  end

  it "says so when there is nothing to tag" do
    expect(RailsMaskedReplica.draft(source)).to eq("# Every table and column already has a valid [replica:...] tag.\n")
  end

  it "writes lines that tag the table as the linter expects" do
    source.exec("CREATE TABLE notes (id bigint PRIMARY KEY, body text, extra jsonb)")
    draft = RailsMaskedReplica.draft(source)

    line = /^change_(table|column)_comment :(\w+), (?::(\w+), )?from: .*?, to: "(.*)"$/
    draft.scan(line) do |kind, table, column, to|
      target_sql = kind == "table" ? "TABLE #{table}" : "COLUMN #{table}.#{column}"
      source.exec("COMMENT ON #{target_sql} IS #{source.escape_literal(to)}")
    end

    expect(RailsMaskedReplica.lint(source)).to be_empty
    expect(only(RailsMaskedReplica.plan(source).tables).columns.map(&:name)).to eq(["id"])
  end
end
