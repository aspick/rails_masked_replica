# rails_masked_replica

Copy a PostgreSQL database into another PostgreSQL database for analysis, masked column by column
with tags in the table and column comments.

```ruby
# A migration in your app decides what may leave the production database.
change_table_comment :users, from: nil, to: "People who signed up [replica:sync]"
change_column_comment :users, :id, from: nil, to: "[replica:public]"
change_column_comment :users, :email, from: nil, to: "Login email [replica:hash]"
change_column_comment :users, :plan, from: nil, to: "Billing plan [replica:public]"
change_column_comment :users, :bio, from: nil, to: "[replica:exclude]"
```

```sh
bin/rails rails_masked_replica:sync   # e.g. hourly from a scheduler
```

The target then has a `users` table with `id`, `email` (an HMAC), `plan` and the descriptions as
comments, and nothing else.

## How it works

- **Tags in comments.** The tags live in the database schema, next to the columns they describe, and
  every change to them goes through a migration and its review. A column without a tag is never copied:
  forgetting a tag hides data instead of leaking it.
- **Whole tables, every run.** Each run reads the source in one `REPEATABLE READ READ ONLY`
  transaction, streams every tagged table out with `COPY ... TO STDOUT`, into `<table>_new` on the
  target with `COPY ... FROM STDIN`, and swaps the tables by rename. There is no change tracking, so
  deletes and writes that skip `updated_at` show up on the next run. This suits databases of up to a
  few GB; the run time grows with the size of the tagged tables.
- **Readers keep working.** Queries on the target read the previous copy until the swap. The swap
  waits at most `lock_timeout` for them; a table that cannot be swapped keeps its previous copy and
  is tried again on the next run.
- **One run at a time.** An advisory lock on the target keeps overlapping runs apart (schedulers
  sometimes start a run twice). Working tables left by a run that was stopped are dropped by the next.
- **Nothing in the logs.** Logs, errors and reports hold table and column names, counts, durations
  and SQLSTATEs, never row values or connection details.

The core needs only the [pg](https://github.com/ged/ruby-pg) gem. In a Rails app, a Railtie adds the
rake tasks.

## Tags

| Tag | Where | Meaning |
| --- | --- | --- |
| `[replica:sync]` | table | Copy this table. Tables without it are not copied. |
| `[replica:public]` | column | Copy the value as it is. |
| `[replica:hash]` | column | Copy an HMAC-SHA256 of the value (lowercase hex, `text`). `NULL` stays `NULL`. |
| `[replica:keys(a,b)]` | `json`/`jsonb` column | Copy a `jsonb` object with only the listed top-level keys. Values that are not objects become `NULL`. |
| `[replica:exclude]` | column | Do not copy (and say that someone decided so). |
| no tag, an unknown tag, two tags | column | Do not copy. `lint` reports it. |

- The rest of the comment is a description for people. It is copied to the target as the comment of
  the table or column, with a note on hashed and `keys` columns.
- A synced table needs a primary key, and every primary key column must be `public`. Otherwise the
  table is not copied (and a copy from an earlier run is dropped).
- The HMAC is computed over the text form of the value, so the same value gives the same hash in
  every table and hashed columns still join. Use `hash` only for columns you need to join or count
  on; `exclude` the rest.
- `keys` copies the whole value under each listed key, nested objects included. List only keys whose
  values are safe as a whole.
- Tags that look like tags but do not parse (`[replica: public]`, `[Replica:public]`) are reported as
  malformed rather than ignored. Tags with another prefix (`[other:...]`) are left alone.
- The prefix is configurable (`config.tag_prefix = "analytics"` gives `[analytics:public]`).

In migrations, write the tags with `replica_tag` (added to `ActiveRecord::Migration` by the Railtie),
which uses the configured prefix and raises `ArgumentError` for an unknown tag or a key the parser could
not read back:

```ruby
add_column :events, :memo, :text, comment: replica_tag(:exclude)
change_column_comment :api_requests, :metadata, from: nil, to: replica_tag(:keys, :status, :duration_ms)

create_table :surveys, comment: replica_tag(:sync) do |t|
  t.text :answer, comment: "Free-form answer #{replica_tag(:public)}"
end
```

Outside migrations, `RailsMaskedReplica.tag(:public)` returns the same string. `db/schema.rb` still
holds the plain comments, since it is dumped from the database. A migration reads the prefix when it
runs: rebuilding a database from old migrations after changing `tag_prefix` writes the new prefix,
and removing the gem breaks those migrations (`db:schema:load` is not affected).

## Installation

```ruby
# Gemfile
gem "rails_masked_replica", github: "aspick/rails_masked_replica"
```

## Configuration

Everything has a default; set only what differs.

```ruby
# config/initializers/rails_masked_replica.rb
RailsMaskedReplica.configure do |config|
  config.source_url = ENV["DATABASE_URL"]            # default; in Rails, falls back to the Active Record config
  config.target_url = ENV["ANALYTICS_DATABASE_URL"]  # default
  config.hmac_key = ENV["REPLICA_HMAC_KEY"]          # default; at least 32 bytes, needed only for hash columns
  config.tag_prefix = "replica"
  config.source_schema = "public"
  config.target_schema = "public"
  config.lock_timeout = "5s"                         # how long a swap may wait for readers
  config.connect_timeout = 10                        # seconds one attempt to connect may take
  config.connect_retry_waits = [5, 15]               # seconds before each new attempt after a timeout
  config.on_failure = ->(report) { MyAlerts.notify("replica sync failed: #{report.summary}") }
end
```

A run refuses to start when the target is not configured or points to the source database, and
fails without copying anything when a column is tagged `hash` but the key is missing or shorter than
32 bytes. Generate a key with `ruby -rsecurerandom -e 'puts SecureRandom.hex(32)'`. Changing the key
changes every hash on the next run.

## Running

```sh
bin/rails rails_masked_replica:sync
```

The task exits 1 when the run failed. `RailsMaskedReplica.sync` does the same from Ruby and returns a
`RailsMaskedReplica::Report` (`status`, `tables`, `dropped_tables`, `problems`, `error`, `summary`).

A run fails when it cannot start, when a table cannot be copied or swapped, or when a tagged table
cannot be synced (no primary key, primary key not public, a broken table tag). Untagged columns do not
fail a run; they are logged as problems and left out.

A database that gives no answer within `connect_timeout` is tried again after each of
`connect_retry_waits`: with the defaults, three attempts over about 50 seconds per database. Each retry
and a connection that needed one are logged (`attempt=2/3 elapsed_ms=15210`), and the error says `timeout`
when the last attempt had no answer either. Every other failure to connect (a refused connection, a wrong
password, an unknown database) is reported at once. The same goes for `freshness` and the other tasks;
where a wait of that length is too long, set shorter waits, or `[]` to try only once.

`config.on_complete` is called with the report after every run; `config.on_failure` after a failed one.
A run skipped because another one holds the lock calls neither.

### On Heroku

Attach the target database to the app under its own name and run the task from Heroku Scheduler:

```sh
heroku addons:create heroku-postgresql:essential-0 --as ANALYTICS_DATABASE
heroku config:set REPLICA_HMAC_KEY=$(ruby -rsecurerandom -e 'puts SecureRandom.hex(32)')
# Scheduler job: bin/rails rails_masked_replica:sync
```

Heroku updates `DATABASE_URL` and `ANALYTICS_DATABASE_URL` when credentials rotate, and the next run
uses the new values. A Scheduler dyno is stopped when the next run is due; the tables swapped before
that keep their new copy and the rest keep the previous one.

## Checking the tags in CI

The comments are part of `db/schema.rb`, so the test database has them. Check them with the same code
the sync uses:

```ruby
# spec/replica_tags_spec.rb
RSpec.describe "replica tags" do
  it "tags every column of every synced table" do
    problems = ActiveRecord::Base.connection_pool.with_connection do |connection|
      RailsMaskedReplica.lint(connection.raw_connection)
    end
    expect(problems.map(&:to_s)).to be_empty
  end
end
```

Or run `bin/rails rails_masked_replica:lint` after `db:schema:load`. `RailsMaskedReplica.plan(connection)`
returns the tables and columns that would be copied (with their modes), for checks of your own, such
as making sure columns your app treats as secret are never `public` or `hash`.

`bin/rails rails_masked_replica:plan` prints the same plan.

## Tagging an existing database

```sh
bin/rails rails_masked_replica:draft                 # every table
TABLES=users,orders bin/rails rails_masked_replica:draft
```

prints `change_table_comment` and `change_column_comment` lines for every table and column without a
valid tag: `sync` on tables, `public` on primary keys and `exclude` on everything else, keeping the
existing descriptions:

```ruby
change_table_comment :orders, from: "Orders", to: "Orders #{replica_tag(:sync)}"
change_column_comment :orders, :id, from: nil, to: replica_tag(:public)
change_column_comment :orders, :buyer_email, from: nil, to: replica_tag(:exclude)
```

Paste them into a migration, delete the tables you do not want to copy, and change `exclude` to
`public` or `hash` only where the data may leave. `from:` is the current comment, so the migration can
be rolled back. `schema_migrations` and `ar_internal_metadata` are skipped. A name in `TABLES` that
does not exist is reported instead of a draft.

## Watching for runs that stop

A failed run calls `on_failure`, but a run that never starts (a scheduler skipping runs, a stuck lock)
cannot report itself. Check the age of the copies from something that runs independently of the sync:

```ruby
class ReplicaFreshnessJob < ApplicationJob
  def perform
    result = RailsMaskedReplica.freshness(max_age: 3.hours)
    MyAlerts.notify("replica is stale: #{result.summary}") unless result.fresh?
  end
end
```

`fresh?` is false when a table's copy is older than `max_age`, when a table never finished a copy,
when nothing was synced yet, or when the target cannot be read. There is also
`MAX_AGE=10800 bin/rails rails_masked_replica:freshness`, which exits 1 when the copies are stale.

## What lands on the target

- One table per synced table, with the copied columns, the primary key, the descriptions as comments
  and fresh statistics (`ANALYZE`). Other indexes, constraints and defaults are not copied.
- Each new copy gets the grants of the previous copy (`GRANT SELECT ON ... TO analyst`, `REVOKE` included),
  re-issued by the role that runs the sync, so the original grantor is not kept. Grants on a column go
  away when the column is no longer copied. The first copy of a table gets the default privileges of
  the sync role. Other changes made to a copy (row-level security policies, triggers, a new owner) do
  not carry over.
- Column types from `pg_catalog` are kept. Extension types (such as `ltree` or `citext`), enums,
  domains, composite types and `reg*` types become `text`, so the target needs no extensions.
  Hashed columns are `text`; `keys` columns are `jsonb`.
- `_sync_status`: one row per synced table with `state` (`synced`, `copying`, `failed`), `row_count`,
  `previous_row_count`, `duration_ms`, `data_as_of` (the time of the source snapshot), `synced_at`,
  `attempted_at` and `error`. Queries can check `data_as_of` before they trust the data.
- `_sync_runs`: one row per run (kept 30 days) with its status, counts and error.

The gem drops only the tables it created (those listed in `_sync_status`): tables that lost their
`sync` tag, were dropped from the source or can no longer be synced. Other tables on the target are
left alone, and a synced table whose name is already taken by one of them is not copied. Next to each
synced table the sync uses the names `<table>_new`, `<table>_pkey` and `<table>_new_pkey`; a synced
table with one of those names is not copied.

Do not create views, foreign keys or other objects that depend on the synced tables: the swap drops
the previous copy, so such a table would fail to swap and keep its old data.

## Security notes

- The tags decide what leaves the source; review them like code. Free text and JSON often carry
  personal data that no column name hints at.
- The source session is read-only (`default_transaction_read_only` and a `READ ONLY` transaction),
  but it uses the credentials you configure. Use a read-only role where your platform offers one.
- The HMAC key is the only thing between a hashed value and a dictionary attack on low-entropy values
  (emails, phone numbers, small ids). Keep it out of the target and out of the repository.
- Rows deleted from the source stay on the target until the next run.

## Limitations

- One source schema per configuration. Views and materialized views are not copied. Partitioned tables
  are copied through their parent; a table that inherits from another (`INHERITS`) is copied as its own
  table, and its rows are not repeated in the parent's copy.
- Tables without a primary key cannot be synced.
- Each run keeps a transaction open on the source for its whole duration. Its sessions lift
  `statement_timeout` and `idle_in_transaction_session_timeout` set for the role, and pin the settings
  that change how values are written as text (time zone, date and interval styles, `lc_monetary`,
  `xmloption`).

## Development

```sh
createdb -E UTF8 -T template0 rails_masked_replica_source_test
createdb -E UTF8 -T template0 rails_masked_replica_target_test
bundle install
bundle exec rake   # specs and RuboCop
```

Set `SOURCE_DATABASE_URL` and `TARGET_DATABASE_URL` to use other databases. The source database needs
the `ltree` extension available (it ships with PostgreSQL's contrib modules).

## License

MIT. See [LICENSE.txt](LICENSE.txt).
