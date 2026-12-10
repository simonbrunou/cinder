### Fixed
- **The Built-in source reads a search mode that a Newznab or Torznab indexer's caps mark
  `available="Yes"` as not available, as Prowlarr does, in caps it fetches after the update
  (#1938).** Cinder now reads a mode in the indexer's `t=caps` answer as available only when its
  `available` attribute is exactly `yes`. Before, `Yes` or `YES` counted too. So for an indexer
  whose caps mark `tv-search` with `available="Yes"`, a season search sent `t=tvsearch` requests
  that Prowlarr does not send, when the tv-search lists `tvdbid` and the series has a TVDB id, or
  lists both `q` and `season`. It now asks such an indexer what it asks one whose caps have no
  `tv-search`: one `t=search` request with the title and the indexer's TV categories, or nothing
  when the caps' `search` mode does not take `q` or the caps list no category that maps to TV.
  Caps that Cinder stored before the update keep the old reading until Cinder fetches them
  again, which a search tries once they are 7 days old.
