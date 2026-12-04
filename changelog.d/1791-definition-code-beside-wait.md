### Changed
- **A Cardigann indexer that waits now names its held definition update, removal or replacement
  (#1791).** When such an update is held, or the indexer's definition was removed or replaced
  upstream, an indexer that was never checked, whose Test got no usable answer, or that waits
  out a limit or failure backoff or its next search after one, now shows a second line under
  the wait's line, such as "Definition update held: it would send credentials to new hosts",
  "Removed upstream" or "Replaced by newer.yml". It shows in the indexers table of `/settings`
  and of the setup wizard, and, while the built-in indexer source is selected, on the indexer's
  dashboard row. Before, only an indexer whose last answer was a success showed that line,
  so a new indexer, or one whose site moved and whose searches now fail, showed the Accept
  update or Switch to button where it had one, but no line naming the reason, and only the
  wait's line on the dashboard. The badge, the dashboard colour and whether the indexer counts
  toward the search gate still follow the wait. A disabled row, or one that needs you first
  (rejected credentials, secrets that can't be decrypted, a definition that no longer loads or
  isn't supported), shows no such line.
