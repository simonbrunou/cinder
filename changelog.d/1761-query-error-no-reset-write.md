### Internal
- **`IndexerStatus.record/3` no longer stores a pending `config_version` reset for a query error
  or a deadline cut (#1761).** It answers `:unchanged` for `{:query_error, code}` and `:deadline`
  while the indexer still has the `config_version` the request started under, and `:dropped`
  otherwise, as before, with no write to the native indexer status row. Before, such an answer
  under the current `config_version` rewrote a row still stored under an older one with the reset
  state. The next write of another answer, or of a Test, now stores that reset.
