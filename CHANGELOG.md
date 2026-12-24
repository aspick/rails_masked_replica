# Changelog

## 0.1.0 (unreleased)

- First version: tags in table and column comments (`sync`, `public`, `hash`, `exclude`, `keys(...)`),
  whole-table copies streamed with COPY and swapped by rename, HMAC-SHA256 for hashed columns,
  `_sync_status` and `_sync_runs` on the target, `lint`, `plan`, `draft` and `freshness`, rake tasks
  and a Railtie.
- `replica_tag(:public)` in migrations (and `RailsMaskedReplica.tag` elsewhere) writes tags with the
  configured prefix and checks them; `draft` writes its lines with it.
- A new copy of a table gets the grants of the previous copy (table and column grants, revokes kept).
- A database that gives no answer within `connect_timeout` (10 seconds) is tried again after each of
  `connect_retry_waits` (5 and 15 seconds). Other failures to connect are still reported at once. The
  error of a connection that timed out now ends with `(PG::ConnectionBad, timeout)`.
