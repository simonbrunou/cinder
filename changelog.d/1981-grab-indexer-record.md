### Added
- **Cinder now tries to record which indexer served each grab whose hand-over to the download
  client ends from this release on, when the release named one (#1981).** A hand-over ends when
  Cinder has tied the download client's id to the movie, episode or book and drops its pending
  entry for the grab. Cinder then tries to write a record of the grab: the release title, the
  download client's id, and the indexer source (`prowlarr` or `native`) and indexer id of the
  release, which is Prowlarr's own id for a Prowlarr release and the Built-in indexer's id for a
  native one. A release that named no indexer gets a record with neither. When the write fails,
  the poller's next pass tries again while the pending entry still exists, except for an anime
  grab, which fails along with its record. The record holds no download link and no secret.
  Nothing removes it, so it stays after the download is imported, cancelled or replaced. An
  operator reads an item's records, newest first, over `bin/cinder rpc` with
  `Cinder.Download.grab_records/2`, as `grab_records(:movie, id)`, `grab_records(:episode, id)`
  or `grab_records(:book_target, id)`. A hand-over that ended before this release has no record.
