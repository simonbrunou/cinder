### Fixed
- **A Newznab or Torznab caps fetch made with the indexer's settings from before an edit to its
  base URL, API path, settings, FlareSolverr proxy or secrets no longer replaces the caps that a
  fetch made with the edited settings stored first (#1778).** Before, the late fetch's caps
  could replace them, and a later Built-in search of that indexer started after the edit could
  then find caps stored under the old settings and try to fetch `t=caps` again. The late fetch
  still answers the search or indexer Test that made it with the caps it fetched.
