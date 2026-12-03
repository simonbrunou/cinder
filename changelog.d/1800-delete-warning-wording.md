### Fixed
- **With the indexer source Built-in, Delete's warning on the only working indexer no longer
  says that searches stop (#1800).** In the indexers table of `/settings` and `/setup`, with the
  indexer source Built-in, Delete's question on the only indexer that is usable or in a running
  limit backoff now says that after the delete no indexer is known to work.
