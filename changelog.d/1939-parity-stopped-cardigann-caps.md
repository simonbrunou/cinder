### Internal
- **A parity run now reads the caps of a Cardigann indexer it sends nothing more, after a
  stop or past its deadline, from the indexer's running copy when that copy runs (#1939).**
  Step 5 of `Cinder.Indexers.ParityRun.run/1` takes the kinds and `tvdb_search` of an
  indexer it stopped, and of every indexer whose turn comes once the deadline has passed, from
  `Cinder.Indexers.ParityRun.IndexerSet.local_caps/2`. For a Cardigann indexer whose copy runs,
  that is what `IndexerSet.caps/3` reads from the copy, with no request and nothing spent from
  the indexer's budget. So the engine gets the kinds the copy takes in place of every kind, and
  when the copy's TV search caps lack `tvdbid`, its coverage check no longer expects the Prowlarr
  query with a TVDB id of a TV search that ran before the stop. A Newznab or Torznab indexer, and
  a Cardigann one whose copy does not run, still keeps every kind and `tvdb_search: nil`. Every
  indexer the run sends nothing more still gets no link check, which reads `not_run` with the
  stop or the deadline. Before, every indexer the run sent nothing more kept every kind and
  `tvdb_search: nil`. A Cardigann indexer linked to Prowlarr whose caps lack `tvdbid`, such
  as Nyaa.si or Torrent9 on prod, could then read `uncovered (prowlarr_not_asked)` on a season
  searched with a TVDB id before the stop, and the report could say it had no search where both
  sides returned matching rows.
