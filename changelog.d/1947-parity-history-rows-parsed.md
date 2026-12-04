### Internal
- **A parity report's history line now names its row count as the rows Prowlarr parsed before
  its filters (#1947).** It reads, for example,
  `history: Alpha (#1) 1 queries, 20 rows parsed before Prowlarr's filters`.
  `Cinder.Indexers.Parity.Text.render/3` prints the same sum of the `query_results` of the run's
  history entries as before. Prowlarr 3.1.0.5799 counts each parsed page's rows as its parser
  returned them, before a Cardigann definition's `andmatch` filter and the search's category
  filter drop any, and writes that count to its history, so the sum can count rows Prowlarr
  never returned to Cinder. Before, the line read `1 queries, 20 results`.
