### Fixed
- **Recording an indexer's answer in its backoff state no longer ends a Built-in indexer search
  or grab when no database connection frees up in time (#1760).** When that record waited for a
  database connection past the connection pool's queue limits, the pool's error used to end the
  work that made the record. A search whose adapter recorded its own answer could lose that
  indexer's results, and the search then read the indexer as crashed. The record of a crashed
  search ended the whole search with the error, and the record of a grab, made once its link was
  fetched, ended the grab. Cinder now skips that one record and logs a warning that names the
  indexer id, as it already did on an SQLite error. Other database reads of a search or grab can
  still fail it this way.
