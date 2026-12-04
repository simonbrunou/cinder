### Fixed
- **The request after one that timed out no longer fails on the timed-out request's late answer
  (#1982).** When a request over a pooled connection timed out waiting for a service's answer,
  the next request to that service could take the same connection, read the late answer meant
  for the timed-out request and fail, with a `CaseClauseError` crash in the log. `finch` 0.24.0
  closes a pooled connection whose request timed out, so the next request no longer reads that
  answer. `finch` goes from 0.23.0 to 0.24.0.
