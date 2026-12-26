### Internal
- **`SeriesDiscoveryLive` skips movie profile and status queries for recommendations (#2279).**
  `SeriesDiscoveryLive.mount/3` supplies an empty movie profile list and
  `RequestHelpers.assign_movie_status/1` assigns an empty map for this view.
