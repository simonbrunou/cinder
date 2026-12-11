### Fixed
- **My requests no longer tells a requester who is not an admin to open a parked movie
  (#1752).** For a movie at No match, Search failed or Import failed, the hint under the request
  ended "Open it to retry." or "Open it to retry or adjust.", yet only an admin can open the
  movie's page. For any other requester the hint now keeps its first sentence and ends "An admin
  can retry it." On an admin's own requests and on `/activity`, the hint still ends "Open it to
  retry." or "Open it to retry or adjust."
