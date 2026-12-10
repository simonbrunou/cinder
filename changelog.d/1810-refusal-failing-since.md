### Fixed
- **A refused definitions answer no longer hides the failing badge and the last run's error on
  the indexer definitions line (#1810).** After Cinder refused an upstream answer as shrunk, as
  too small for a first load or as needing a newer Cinder, the line showed the refusal's alert
  but never "Update failing since <date>" or the last run's error. With a set loaded, the badge
  now shows as it does without a refusal: once a run since the last success has failed or been
  refused, every later run has too, and that success, or the set's load when no run succeeded, is
  more than 72 hours old. The last run's error then shows with it when that run failed, and none
  shows when that run was refused. Before any set is loaded, the last run's error shows in "Indexer
  definitions not loaded yet" at once when that run failed. The refusal's alert stays, with
  Accept smaller set for a shrunk or too-small answer.
