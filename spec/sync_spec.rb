# frozen_string_literal: true

RSpec.describe "RailsMaskedReplica.sync", :db do
  def create_accounts
    source.exec(<<~SQL)
      CREATE TABLE accounts (
        id bigint PRIMARY KEY, email text, plan varchar(20), memo text, path ltree, settings jsonb,
        created_at timestamptz NOT NULL DEFAULT now()
      );
      COMMENT ON TABLE accounts IS 'Accounts of the service [replica:sync]';
      COMMENT ON COLUMN accounts.id IS '[replica:public]';
      COMMENT ON COLUMN accounts.email IS 'Login email [replica:hash]';
      COMMENT ON COLUMN accounts.plan IS 'Billing plan [replica:public]';
      COMMENT ON COLUMN accounts.memo IS 'Free text [replica:exclude]';
      COMMENT ON COLUMN accounts.path IS '[replica:public]';
      COMMENT ON COLUMN accounts.settings IS 'Settings [replica:keys(theme,size)]';
      COMMENT ON COLUMN accounts.created_at IS '[replica:public]';
      INSERT INTO accounts (id, email, plan, memo, path, settings) VALUES
        (1, 'a@example.com', 'free', 'secret memo', 'a.b', '{"theme": "dark", "size": 2, "token": "t0p"}'),
        (2, NULL, 'pro', NULL, NULL, '["not", "an", "object"]'),
        (3, 'c@example.com', NULL, 'x', 'c', NULL);
    SQL
  end

  def create_orders
    source.exec(<<~SQL)
      CREATE TABLE orders (id bigint PRIMARY KEY, buyer_email text, total integer);
      COMMENT ON TABLE orders IS '[replica:sync]';
      COMMENT ON COLUMN orders.id IS '[replica:public]';
      COMMENT ON COLUMN orders.buyer_email IS '[replica:hash]';
      COMMENT ON COLUMN orders.total IS '[replica:public]';
      INSERT INTO orders VALUES (10, 'a@example.com', 500), (11, 'z@example.com', 700);
    SQL
  end

  def sync
    RailsMaskedReplica.sync
  end

  it "copies public columns, hashes hash columns, keeps listed keys and leaves out the rest" do
    create_accounts

    report = sync

    expect(report).to be_success
    expect(report.synced_tables.map { |table| [table.name, table.rows] }).to eq([["accounts", 3]])
    expect(target_columns("accounts")).to eq(
      "id" => "bigint", "email" => "text", "plan" => "character varying(20)", "path" => "text",
      "settings" => "jsonb", "created_at" => "timestamp with time zone"
    )
    rows = target_rows("SELECT id, email, plan, path, settings::text FROM accounts ORDER BY id")
    expect(rows).to eq([
                         { "id" => "1", "email" => hmac("a@example.com"), "plan" => "free", "path" => "a.b",
                           "settings" => '{"size": 2, "theme": "dark"}' },
                         { "id" => "2", "email" => nil, "plan" => "pro", "path" => nil, "settings" => nil },
                         { "id" => "3", "email" => hmac("c@example.com"), "plan" => nil, "path" => "c",
                           "settings" => nil }
                       ])
  end

  it "gives the same value the same hash in every table, so hashed columns join" do
    create_accounts
    create_orders

    sync

    joined = target_rows("SELECT o.id FROM orders o JOIN accounts a ON a.email = o.buyer_email")
    expect(joined).to eq([{ "id" => "10" }])
  end

  it "copies the descriptions of the comments without the tags" do
    create_accounts

    sync

    table_comment = target.exec("SELECT obj_description('accounts'::regclass, 'pg_class')").getvalue(0, 0)
    column_comments = target_rows(<<~SQL).to_h { |row| [row["attname"], row["comment"]] }
      SELECT attname, col_description(attrelid, attnum) AS comment
      FROM pg_attribute WHERE attrelid = 'accounts'::regclass AND attnum > 0
    SQL
    expect(table_comment).to eq("Accounts of the service")
    expect(column_comments).to eq(
      "id" => nil, "email" => "Login email (masked: HMAC-SHA256 hex)", "plan" => "Billing plan", "path" => nil,
      "settings" => "Settings (only keys: theme, size)", "created_at" => nil
    )
  end

  it "records the status of each table and of the run" do
    create_accounts

    report = sync

    status = only(target_rows("SELECT * FROM _sync_status"))
    expect(status).to include("table_name" => "accounts", "state" => "synced", "row_count" => "3", "error" => nil)
    expect(status["data_as_of"]).to eq(report.data_as_of)
    run = only(target_rows("SELECT * FROM _sync_runs"))
    expect(run).to include("status" => "succeeded", "tables_synced" => "1", "tables_failed" => "0")
  end

  it "replaces every row on the next run, including deletes and updates that skip updated_at" do
    create_accounts
    sync
    source.exec("DELETE FROM accounts WHERE id = 1; UPDATE accounts SET plan = 'team' WHERE id = 2")

    report = sync

    expect(report).to be_success
    expect(target_rows("SELECT id, plan FROM accounts ORDER BY id")).to eq(
      [{ "id" => "2", "plan" => "team" }, { "id" => "3", "plan" => nil }]
    )
    expect(report.synced_tables.first.previous_rows).to eq(3)
    expect(target.exec("SELECT previous_row_count FROM _sync_status").getvalue(0, 0)).to eq("3")
  end

  it "follows column and tag changes, and keeps the primary key name stable" do
    create_accounts
    sync
    source.exec(<<~SQL)
      ALTER TABLE accounts ADD COLUMN country text DEFAULT 'JP';
      COMMENT ON COLUMN accounts.country IS '[replica:public]';
      COMMENT ON COLUMN accounts.plan IS '[replica:exclude]';
    SQL

    2.times { expect(sync).to be_success }

    expect(target_columns("accounts").keys).to eq(%w[id email path settings created_at country])
    constraint = target.exec("SELECT conname FROM pg_constraint WHERE conrelid = 'accounts'::regclass")
    expect(constraint.column_values(0)).to eq(["accounts_pkey"])
    expect(target_table?("accounts_new")).to be(false)
  end

  it "drops a table that lost its sync tag" do
    create_accounts
    create_orders
    sync
    source.exec("COMMENT ON TABLE orders IS NULL")

    report = sync

    expect(report.dropped_tables).to eq(["orders"])
    expect(target_table?("orders")).to be(false)
    expect(target_rows("SELECT table_name FROM _sync_status")).to eq([{ "table_name" => "accounts" }])
  end

  it "copies tagged columns and reports untagged ones without failing the run" do
    create_accounts
    source.exec("ALTER TABLE accounts ADD COLUMN phone text")

    report = sync

    expect(report).to be_success
    expect(report.problems.map(&:to_s)).to eq(["accounts.phone: has no [replica:...] tag"])
    expect(target_columns("accounts")).not_to have_key("phone")
  end

  it "fails the run and drops the copy when a table cannot be synced any more" do
    create_accounts
    sync
    source.exec("COMMENT ON COLUMN accounts.id IS '[replica:hash]'")
    failures = []
    RailsMaskedReplica.config.on_failure = ->(report) { failures << report }

    report = sync

    expect(report.status).to eq(:failed)
    expect(report.blocking_problems.map(&:code)).to eq([:primary_key_not_public])
    expect(report.dropped_tables).to eq(["accounts"])
    expect(target_table?("accounts")).to be(false)
    expect(failures).to eq([report])
  end

  it "refuses to hash without a strong enough key and copies nothing" do
    create_accounts
    RailsMaskedReplica.config.hmac_key = "short"

    report = sync

    expect(report.status).to eq(:failed)
    expect(report.error).to include("at least 32 bytes")
    expect(target_table?("accounts")).to be(false)
    expect(target_rows("SELECT status FROM _sync_runs")).to eq([{ "status" => "failed" }])
  end

  it "does not need a key when no column is hashed" do
    create_accounts
    source.exec("COMMENT ON COLUMN accounts.email IS '[replica:exclude]'")
    RailsMaskedReplica.config.hmac_key = nil

    expect(sync).to be_success
  end

  it "reads the key from REPLICA_HMAC_KEY" do
    create_accounts
    RailsMaskedReplica.config.hmac_key = nil
    ENV["REPLICA_HMAC_KEY"] = DatabaseHelpers::HMAC_KEY

    expect(sync).to be_success
    expect(target.exec("SELECT email FROM accounts WHERE id = 1").getvalue(0, 0)).to eq(hmac("a@example.com"))
  ensure
    ENV.delete("REPLICA_HMAC_KEY")
  end

  it "leaves alone a target table it did not create" do
    create_orders
    target.exec("CREATE TABLE orders (id bigint, note text); INSERT INTO orders VALUES (1, 'mine')")

    report = sync

    expect(report.status).to eq(:failed)
    expect(report.failed_tables.first.error).to include("does not manage")
    expect(target_rows("SELECT note FROM orders")).to eq([{ "note" => "mine" }])
  end

  it "does nothing when another run holds the lock" do
    create_accounts
    other = PG.connect(DatabaseHelpers::TARGET_URL)
    other.exec_params("SELECT pg_advisory_lock($1)", [RailsMaskedReplica.config.advisory_lock_key])
    completed = []
    RailsMaskedReplica.config.on_complete = ->(report) { completed << report }

    report = sync

    expect(report).to be_skipped
    expect(target_table?("accounts")).to be(false)
    expect(completed).to be_empty
  ensure
    other&.close
  end

  it "removes working tables left by a run that was stopped" do
    create_accounts
    sync
    target.exec("CREATE TABLE accounts_new (leftover integer)")

    expect(sync).to be_success
    expect(target_table?("accounts_new")).to be(false)
  end

  it "handles table names close to the identifier limit" do
    name = "t#{"x" * 60}"
    source.exec(<<~SQL)
      CREATE TABLE #{name} (id bigint PRIMARY KEY);
      COMMENT ON TABLE #{name} IS '[replica:sync]';
      COMMENT ON COLUMN #{name}.id IS '[replica:public]';
      INSERT INTO #{name} VALUES (1);
    SQL

    2.times { expect(sync).to be_success }
    expect(target.exec("SELECT count(*) FROM #{name}").getvalue(0, 0)).to eq("1")
  end

  it "keeps the previous copy when the swap has to wait too long for a reader" do
    create_accounts
    sync
    source.exec("UPDATE accounts SET plan = 'changed'")
    RailsMaskedReplica.config.lock_timeout = "100ms"
    reader = PG.connect(DatabaseHelpers::TARGET_URL)
    reader.exec("BEGIN; SELECT * FROM accounts")

    report = sync

    expect(report.status).to eq(:failed)
    expect(report.failed_tables.first.error).to include("swap failed on accounts", "SQLSTATE 55P03")
    reader.exec("ROLLBACK")
    expect(target_rows("SELECT DISTINCT plan FROM accounts WHERE id = 1")).to eq([{ "plan" => "free" }])
    expect(target_table?("accounts_new")).to be(false)
    expect(target.exec("SELECT state FROM _sync_status").getvalue(0, 0)).to eq("failed")
    expect(sync).to be_success
  ensure
    reader&.close
  end

  it "keeps row values out of errors and goes on with the next table" do
    source.exec(<<~SQL)
      CREATE TABLE events (id bigint PRIMARY KEY, payload json);
      COMMENT ON TABLE events IS '[replica:sync]';
      COMMENT ON COLUMN events.id IS '[replica:public]';
      COMMENT ON COLUMN events.payload IS '[replica:keys(a)]';
      INSERT INTO events VALUES (1, '{"a": "s3cr3t\\u0000"}');
    SQL
    create_orders

    report = sync

    failure = only(report.failed_tables)
    expect(failure.name).to eq("events")
    expect(failure.error).to match(/\Acopy failed on events \(PG::\w+, SQLSTATE \w{5}\)\z/)
    expect(report.synced_tables.map(&:name)).to eq(["orders"])
    expect(log.string).not_to include("s3cr3t")
    expect(target.exec("SELECT error FROM _sync_status WHERE table_name = 'events'").getvalue(0, 0))
      .not_to include("s3cr3t")
  end

  it "keeps connection details out of errors" do
    RailsMaskedReplica.config.target_url = "postgres://someone:hunter2@127.0.0.1:1/nowhere"

    report = sync

    expect(report.error).to eq("could not connect to the target database (PG::ConnectionBad)")
  end

  it "refuses to copy into the source database" do
    create_accounts
    # A different string for the same database, so that the check has to find the source session.
    url = DatabaseHelpers::SOURCE_URL
    RailsMaskedReplica.config.target_url = "#{url}#{url.include?("?") ? "&" : "?"}connect_timeout=5"

    report = sync

    expect(report.error).to eq("the source and the target are the same database")
    expect(source.exec("SELECT count(*) FROM accounts").getvalue(0, 0)).to eq("3")
  end

  it "refuses to run without a target" do
    RailsMaskedReplica.config.target_url = nil

    expect(sync.error).to eq("the target database is not configured")
  end

  it "writes into the configured target schema" do
    create_accounts
    RailsMaskedReplica.config.target_schema = "analytics"

    expect(sync).to be_success
    expect(target_table?("accounts", schema: "analytics")).to be(true)
    expect(target_table?("_sync_status", schema: "analytics")).to be(true)
    expect(target_table?("accounts")).to be(false)
  end

  it "copies a parent table without the rows of the tables that inherit from it" do
    source.exec(<<~SQL)
      CREATE TABLE events (id bigint PRIMARY KEY, kind text);
      CREATE TABLE archived_events () INHERITS (events);
      ALTER TABLE archived_events ADD PRIMARY KEY (id);
      COMMENT ON TABLE events IS '[replica:sync]';
      COMMENT ON TABLE archived_events IS '[replica:sync]';
      COMMENT ON COLUMN events.id IS '[replica:public]';
      COMMENT ON COLUMN events.kind IS '[replica:public]';
      COMMENT ON COLUMN archived_events.id IS '[replica:public]';
      COMMENT ON COLUMN archived_events.kind IS '[replica:public]';
      INSERT INTO events VALUES (1, 'live');
      INSERT INTO archived_events VALUES (1, 'old');
    SQL

    expect(sync).to be_success
    expect(target_rows("SELECT kind FROM events")).to eq([{ "kind" => "live" }])
    expect(target_rows("SELECT kind FROM archived_events")).to eq([{ "kind" => "old" }])
  end

  it "copies a partitioned table through its parent" do
    source.exec(<<~SQL)
      CREATE TABLE readings (id bigint, taken_on date, PRIMARY KEY (id, taken_on)) PARTITION BY RANGE (taken_on);
      CREATE TABLE readings_2026 PARTITION OF readings FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');
      COMMENT ON TABLE readings IS '[replica:sync]';
      COMMENT ON COLUMN readings.id IS '[replica:public]';
      COMMENT ON COLUMN readings.taken_on IS '[replica:public]';
      INSERT INTO readings VALUES (1, '2026-03-01'), (2, '2026-04-01');
    SQL

    expect(sync).to be_success
    expect(target.exec("SELECT count(*) FROM readings").getvalue(0, 0)).to eq("2")
    expect(target_table?("readings_2026")).to be(false)
  end

  it "keeps money and xml values whatever the servers' defaults" do
    source.exec(<<~SQL)
      CREATE TABLE payments (id bigint PRIMARY KEY, amount money, receipt xml);
      COMMENT ON TABLE payments IS '[replica:sync]';
      COMMENT ON COLUMN payments.id IS '[replica:public]';
      COMMENT ON COLUMN payments.amount IS '[replica:public]';
      COMMENT ON COLUMN payments.receipt IS '[replica:public]';
      SET lc_monetary = 'C';
      INSERT INTO payments VALUES (1, 1234.56, XMLPARSE(CONTENT 'a <b>fragment</b>'));
    SQL
    database = target.exec("SELECT current_database()").getvalue(0, 0)
    target.exec("ALTER DATABASE #{PG::Connection.quote_ident(database)} SET xmloption = document")

    expect(sync).to be_success
    source.exec("SET lc_monetary = 'C'")
    target.exec("SET lc_monetary = 'C'; SET xmloption = content")
    expect(target_rows("SELECT amount::numeric, receipt::text FROM payments"))
      .to eq(source.exec("SELECT amount::numeric, receipt::text FROM payments").to_a)
  ensure
    target.exec("ALTER DATABASE #{PG::Connection.quote_ident(database)} RESET xmloption") if database
  end

  it "lifts the timeouts of the role for its own sessions" do
    database = source.exec("SELECT current_database()").getvalue(0, 0)
    source.exec("ALTER DATABASE #{PG::Connection.quote_ident(database)} SET statement_timeout = '5s'")

    settings = RailsMaskedReplica::Connections.with_source(RailsMaskedReplica.config) do |connection|
      connection.exec("SELECT current_setting('statement_timeout') AS s, " \
                      "current_setting('idle_in_transaction_session_timeout') AS i").first
    end

    expect(settings).to eq("s" => "0", "i" => "0")
  ensure
    source.exec("ALTER DATABASE #{PG::Connection.quote_ident(database)} RESET statement_timeout") if database
  end

  it "records an unexpected error as a failed run" do
    create_accounts
    allow_any_instance_of(RailsMaskedReplica::TableCopier).to receive(:copy).and_raise(TypeError, "secret value")

    report = sync

    expect(report.error).to eq("unexpected error (TypeError)")
    expect(target_rows("SELECT status, error FROM _sync_runs"))
      .to eq([{ "status" => "failed", "error" => "unexpected error (TypeError)" }])
    expect(log.string).not_to include("secret value")
  end

  # pg_monitor is a role every server has; the grants go away with the tables.
  def privileges(*checks)
    target.exec(checks.map { |check| "SELECT #{check}" }.join(" UNION ALL ")).column_values(0)
  end

  it "keeps the grants on a copy when it is replaced" do
    create_accounts
    expect(sync).to be_success
    target.exec(<<~SQL)
      GRANT SELECT ON accounts TO pg_monitor WITH GRANT OPTION;
      GRANT UPDATE (plan) ON accounts TO PUBLIC;
      GRANT UPDATE (path) ON accounts TO pg_monitor;
    SQL
    source.exec("COMMENT ON COLUMN accounts.path IS '[replica:exclude]'")

    expect(sync).to be_success
    expect(privileges("has_table_privilege('pg_monitor', 'accounts', 'SELECT WITH GRANT OPTION')",
                      "has_column_privilege('public', 'accounts', 'plan', 'UPDATE')",
                      "has_table_privilege('public', 'accounts', 'UPDATE')",
                      "has_column_privilege('pg_monitor', 'accounts', 'created_at', 'UPDATE')"))
      .to eq(%w[t t f f])
    expect(target_columns("accounts")).not_to include("path")
  end

  it "keeps a revoke on a copy instead of the default privileges" do
    target.exec("ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO pg_monitor")
    create_accounts
    expect(sync).to be_success
    expect(privileges("has_table_privilege('pg_monitor', 'accounts', 'SELECT')")).to eq(%w[t])
    target.exec("REVOKE SELECT ON accounts FROM pg_monitor")

    expect(sync).to be_success
    expect(privileges("has_table_privilege('pg_monitor', 'accounts', 'SELECT')")).to eq(%w[f])
  ensure
    target.exec("ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE SELECT ON TABLES FROM pg_monitor")
  end

  it "calls on_complete after every run" do
    create_accounts
    completed = []
    RailsMaskedReplica.config.on_complete = ->(report) { completed << report.status }

    sync

    expect(completed).to eq([:succeeded])
  end
end
