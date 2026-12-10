### Fixed
- **Import from Prowlarr no longer holds the Settings and setup pages while it reads Prowlarr
  (#1852).** Opening the dialog shows "Loading…" with Cancel while Prowlarr's answers come in.
  Import shows "Importing…" in the row of Cancel and Import, below the rows, which stay
  read-only.
  Meanwhile the rest of the page keeps answering, such as an indexer's enable switch. Before, the
  page answered nothing until Prowlarr's reads ended. Cancel while the dialog loads drops what it
  read. Cancel during an import closes the dialog and lets the import run to its end, and the
  table then lists the indexers it created. An import also runs to its end when the page is
  closed.
