### Fixed
- **A Built-in indexer search no longer counts a database connection error in an indexer's own
  search as a failure of that indexer (#2000).** The search of each indexer reads Cinder's
  database before it sends its requests, for the indexer's backoff state among others. When such
  a read waited for a database connection past the connection pool's queue limits, the search
  read that indexer as crashed and tried to record a failure in its backoff state, and a
  recorded failure made later searches skip the indexer for at least a minute. Cinder now
  reports that indexer as "Cinder's database unavailable" and records no failure for it. The
  search still counts as incomplete. The reads a search makes before it searches any indexer,
  and a grab's reads, can still fail the whole search or grab this way.
