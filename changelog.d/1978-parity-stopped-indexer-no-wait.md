### Internal
- **A parity run's read of each indexer's caps and link check, after the first tries, no longer
  waits for the spacing of an indexer the run stopped (#1978).** That read sends a stopped
  indexer nothing, so `engine_indexers/2` in `Cinder.Indexers.ParityRun` now skips its wait for
  that indexer's spacing. Every other indexer still waits for its spacing, the deadline at most,
  and gets no link check once the deadline has passed. Before, the read waited up to one
  `indexer_spacing_ms:` for a stopped indexer too.
