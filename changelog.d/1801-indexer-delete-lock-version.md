### Fixed
- **Delete in the indexers table no longer deletes an indexer that another tab edited after the
  page last read the table (#1801).** On `/settings` and `/setup`, a Delete of an indexer that
  another tab edited, turned on or off, or accepted a definition update for after the page last
  read the table now deletes nothing, keeps the row, and says "<name> could not be saved.
  Reload the page." under the table, as the enable switch does. Before, it deleted that indexer
  and said "<name> deleted.". The page reads the table again after its own saves and at the
  other times it already did, such as when a Test ends, so a Delete right after the same page
  saved that row's Edit or enable switch still deletes, unless another tab changed the indexer
  since.

### Internal
- **`Cinder.Indexers.delete/3` takes the `lock_version` the caller read (#1801).** It replaces
  `delete/2`, and a stale version returns `{:error, changeset}` with an error on `lock_version`
  tagged `stale: true`, as an edit's stale refusal does.
