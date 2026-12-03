### Fixed
- **A built-in indexer never checked now names its last Test when that Test, run under its
  current settings, got no usable answer (#1779).** Before, such an indexer whose Test was
  answered with a query error, such as Newznab code 201, kept reading "Not checked yet: press
  Test in Settings" right after the Test. Its line now reads "Not answered yet. Last Test at
  14:07: Query refused (code 201)" on its dashboard row and in the `/settings` indexers table,
  and wherever the dashboard's Indexers row or the `/setup` checklist names that indexer. A
  Cardigann Test whose page gave no row because a limit cut it reads the same way with its own
  cause. The settings table then shows no separate "Last Test" line for that indexer. Its
  dashboard row stays yellow, and it still does not count as working. After an edit that
  changes its settings, such as its API path, it reads "Not checked yet: press Test in Settings"
  again, until a Test runs under the new settings or a search's answer changes its state.
