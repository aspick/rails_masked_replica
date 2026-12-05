# frozen_string_literal: true

RSpec.describe "RailsMaskedReplica.draft", :db do
  # Runs the draft the way a migration would, with comments written straight to the source.
  # Like Rails, it needs from: to match the current comment, so that the migration can be rolled back.
  let(:migration_class) do
    Class.new do
      include RailsMaskedReplica::MigrationHelpers

      def initialize(connection)
        @connection = connection
      end

      def change_table_comment(table, from:, to:)
        apply("TABLE #{quote(table)}", "obj_description(#{literal(table)}::regclass, 'pg_class')", from, to)
      end

      def change_column_comment(table, column, from:, to:)
        position = "(SELECT attnum FROM pg_attribute WHERE attrelid = #{literal(table)}::regclass " \
                   "AND attname = #{literal(column)})"
        apply("COLUMN #{quote(table)}.#{quote(column)}", "col_description(#{literal(table)}::regclass, #{position})",
              from, to)
      end

      private

      def apply(object, current_sql, from, to)
        current = @connection.exec("SELECT #{current_sql}").getvalue(0, 0)
        raise "from: #{from.inspect} does not match the comment #{current.inspect}" unless current == from

        @connection.exec("COMMENT ON #{object} IS #{@connection.escape_literal(to)}")
      end

      def quote(name) = PG::Connection.quote_ident(name.to_s)
      def literal(name) = @connection.escape_literal(name.to_s)
    end
  end

  def run_draft(draft)
    migration_class.new(source).instance_eval(draft)
  end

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

      change_table_comment :accounts, from: "Accounts", to: "Accounts #{replica_tag(:sync)}"
      change_column_comment :accounts, :id, from: nil, to: replica_tag(:public)
      change_column_comment :accounts, :email, from: "Login \"email\"", to: "Login \"email\" #{replica_tag(:exclude)}"
      change_column_comment :accounts, :note, from: "Note [replica:pubilc]", to: "Note #{replica_tag(:exclude)}"
    RUBY
  end

  it "keeps descriptions that look like Ruby as they are" do
    source.exec(<<~'SQL')
      CREATE TABLE notes (id bigint PRIMARY KEY);
      COMMENT ON TABLE notes IS 'Uses #{x}, #@y and a \ backslash';
    SQL

    run_draft(RailsMaskedReplica.draft(source))

    expect(source.exec("SELECT obj_description('notes'::regclass, 'pg_class')").getvalue(0, 0))
      .to eq("Uses \#{x}, \#@y and a \\ backslash [replica:sync]")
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
      .to include(%(change_column_comment :notes, :id, from: "Id [replica:exclude]", to: "Id \#{replica_tag(:public)}"))
  end

  it "names the tables asked for that do not exist" do
    source.exec("CREATE TABLE users (id bigint PRIMARY KEY)")

    expect(RailsMaskedReplica.draft(source, tables: %w[user users])).to eq("# No such table: user\n")
  end

  it "says so when there is nothing to tag" do
    expect(RailsMaskedReplica.draft(source)).to eq("# Every table and column already has a valid [replica:...] tag.\n")
  end

  it "writes a migration that tags the table as the linter expects, with the configured prefix" do
    RailsMaskedReplica.config.tag_prefix = "analytics"
    source.exec(<<~SQL)
      CREATE TABLE notes (id bigint PRIMARY KEY, body text, extra jsonb);
      COMMENT ON COLUMN notes.body IS 'Body';
    SQL

    run_draft(RailsMaskedReplica.draft(source))

    expect(source.exec("SELECT col_description('notes'::regclass, 2)").getvalue(0, 0)).to eq("Body [analytics:exclude]")
    expect(RailsMaskedReplica.lint(source)).to be_empty
    expect(only(RailsMaskedReplica.plan(source).tables).columns.map(&:name)).to eq(["id"])
  end
end
