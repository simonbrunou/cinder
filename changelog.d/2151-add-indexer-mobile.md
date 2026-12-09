### Changed
- **The indexer dialogs fill a phone's screen, and Add indexer's sites get filters (#2151).**
  Below 640 px wide, Add indexer, Edit, Import from Prowlarr, FlareSolverr URL, Accept update and
  Switch take the whole screen. Their title and a Close button stay at the top while the rest
  scrolls. Wider screens keep the centred card, with the same Close button. In Add indexer, the
  search box stays at the top of the list. Once the indexer definitions have loaded, it comes with
  a count of the sites Cinder can run that the list shows, and a Filters button that opens filters
  by privacy (Public, Semi-private, Private), category (Movies, TV, E-books, Audiobooks) and
  language. Checks in one group add up, and the groups and the search narrow the list together.
  Newznab and Torznab stay listed under any filter. Each site Cinder can run takes at most two
  lines, its description cut to one. Sites Cinder cannot run yet move behind a "Show N
  unavailable sites" button at the end of the list. Closing the dialog clears the search and the
  filters.

### Internal
- **The indexer definitions store keeps each copy's category names (#2151).** The stored load result
  of each copy that parses gains the category names its definition lists, which the category filter
  reads. The loader's revision rises, so after the upgrade Cinder checks every stored copy again
  when it starts. Until that check ends, which took about 30 s for 582 copies on a 16-core host, a
  search does not ask any Cardigann indexer, and a grab from one is a capped retry.
