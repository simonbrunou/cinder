### Internal
- **Cardigann settings cleanups (#1869).** `Cinder.Indexers.update/5` calls
  `Definitions.switch_pin/2` for a Switch from its own private step, after the row's save and
  before the audit row, so the private `audit_edit/3` writes only the audit row.
  `CinderWeb.IndexerStateText.feature/1`, which only called `CinderWeb.DefinitionText.feature/1`,
  is gone, and its two callers call `DefinitionText.feature/1`. `CinderWeb.CardigannDialog` and
  `CinderWeb.IndexerDialog` hold their form state in a struct instead of a map.
