### Fixed
- **Cinder now waits a Cardigann definition's `requestDelay` above 2 s, up to 60 s, before any
  retry of a request that answered HTTP 502, 503, 504 or 408 (#1772).** Cinder sent such a
  retry 2 s after the first answer whatever the `requestDelay`, so a definition that asks for
  5 s between requests got two requests 2 s apart. The retry of a search or Test request now
  waits the longer of 2 s and the `requestDelay`, at most 60 s, while the request still holds
  its indexer's turn, so other requests to that indexer wait behind it. A redirect hop and a
  page sent under a login session wait the same. When that wait does not fit before the
  search's deadline, the retry is not sent and no failure is recorded, as for a 2 s retry the
  deadline cut before. When it does not fit in the Test's 90 s budget, the retry is not sent
  and the Test ends as a timeout failure, as a Test the budget cuts did before.
