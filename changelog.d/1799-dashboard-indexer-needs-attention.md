### Fixed
- **While the indexer source is Built-in, the dashboard row of an indexer you must act on reads
  "Needs attention" now, not "Unreachable" (#1799).** The row of an enabled indexer whose
  credentials were rejected or can't be decrypted, whose definition no longer loads, or that
  isn't supported now shows the badge the indexers table in `/settings` shows for that state:
  "Needs attention" with a circled exclamation mark. Its hover text still names the reason. The
  "Indexers" row above those rows, and each other red row of the dashboard's service list,
  still read "Unreachable".
