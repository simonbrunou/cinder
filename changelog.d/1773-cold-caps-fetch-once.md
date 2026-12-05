### Fixed
- **A Built-in search that waits for a Newznab or Torznab indexer behind another search's
  caps fetch now uses the caps that fetch stored, when both searches started under the same
  connection settings of the indexer, instead of sending its own `t=caps` (#1773).** Before,
  the waiting search sent its own `t=caps` even when the other fetch had just stored usable
  caps. A search now reads the stored caps again once it holds the indexer's slot. When the
  other fetch failed or stored no caps, or an edit to the indexer's base URL, API path, settings,
  FlareSolverr proxy or secrets came between the two searches' starts, it tries to send its own
  `t=caps`: the indexer's backoff state can still hold it back, and the search's deadline can
  pass first. A search keeps the settings it started with, so an edit made after it started
  reaches the next search. The wait itself stays: the slot the search held for that read counts
  as used, so the next request to the indexer still starts at least 2 s after it. The indexer
  Test still refetches the caps whatever the stored row holds.
