### Internal
- **The parity check's timing cut now drops a row from both sides of a call when either side's copy
  of it is dated after the cut (#1970).** `Cinder.Indexers.Parity.Rows.cut/3` takes each row of
  an aligned call pair published after the cut time, on either side, and drops every row of the
  same configured indexer, title and size from both sides, whatever their own times. A row of a
  Prowlarr indexer the map does not name matches only rows of that Prowlarr indexer. A row with no
  publication time drops no other row. Native's `dateparse` filter reads a `dd/MM/yyyy` date as
  midnight UTC, where Prowlarr's reads it as midnight on its host's clock, so the two sides can
  date one row on either side of the cut. Before, the cut dropped each side's late rows alone, so
  such a row of a covered indexer could print a row difference of one Prowlarr-only or one
  Native-only copy and fail the run. The report's
  "Known differences not applied" section adds a line for the picks that rank or wait by
  publication time, which the cut cannot fix.
