### Internal
- **Skip TV availability reads for movie recommendations and collection parts (#2269).**
  `RequestHelpers.assign_available_series/1` assigns an empty set on `MovieDiscoveryLive`
  and on the collection page of `EntityDiscoveryLive`. Both grids contain only movies.
