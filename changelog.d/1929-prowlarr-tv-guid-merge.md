### Fixed
- **A Prowlarr TV search by TVDB id now merges the two copies of a release that its id search and
  its title search for one season both found on one indexer, when Prowlarr reports one guid for
  both (#1929).** Prowlarr gives each of its searches' copies of one release a download link of
  its own, so Cinder kept two results for such a release, one per search. It now matches the two
  copies by their indexer and their guid. Prowlarr reports one guid for both copies when the
  indexer's item carries its own guid. For a Newznab or Torznab item with no `<guid>` element it
  makes up a new guid on each search, and those two copies still keep one result each, as does a
  copy that carries no indexer id.
