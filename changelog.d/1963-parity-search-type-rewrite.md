### Internal
- **A parity run now reads a Prowlarr history entry typed `search` as one of its `tvsearch`,
  `movie` or `book` requests only when the try's Prowlarr requests carried an indexer whose
  `implementation` Prowlarr lists as `Newznab` or `Torznab` (#1963).** Prowlarr 3.1 writes `search`
  in place of a `tvsearch`, `movie` or `book` request's type only through its Newznab request
  generator, which only those two implementations run, and it hands every indexer of a request the
  same criteria. With no such indexer in a try's requests nothing rewrites the type, so another
  client's `search` of the same term, categories and ids could read a cell as covered. The run
  now reads `GET /api/v1/indexer` before its first search and keeps the `implementation` of each
  mapped Prowlarr indexer the list names. It records the Prowlarr ids that each try's requests
  carried, whether or not a request reached Prowlarr. `Cinder.Indexers.Parity.compare/1` reads a
  mapped id the list does not name as one that cannot rewrite. A failed read of that list, or an
  answer that is not a list of objects each with an integer `id` and a string `implementation`,
  refuses the run with `Parity run failed: prowlarr_indexers`. Before, an entry typed `search`
  matched a request of any type.
