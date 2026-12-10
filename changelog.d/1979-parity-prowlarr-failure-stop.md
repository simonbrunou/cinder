### Internal
- **A parity run's stop that a new Prowlarr backoff set now reads `prowlarr_failure`, not
  `rate_limited` (#1979).** `after_status/2` in `Cinder.Indexers.ParityRun` stops a mapped
  indexer whose Prowlarr status shows a backoff with a failure date no earlier than the second
  the try's first side started, or with no failure date and no identical entry in the status
  read before the run. That stop now carries the reason `:prowlarr_failure`, and the report prints
  `inconclusive (prowlarr_failure)`, `inconclusive prowlarr_failure` and
  `not_run (stopped prowlarr_failure)`. Prowlarr's status names no cause, so the reason covers a
  limit and a server error alike. A Native limit or HTTP 429 still reads `rate_limited`, and a
  budget or Native limit stop earlier in the same try keeps its own reason. Before, this stop
  read `rate_limited` too: on #1688's first run NZBgeek's stop read `rate_limited` while its
  Native answer was an HTTP 500.
