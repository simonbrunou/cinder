### Fixed
- **A library scan under Jellyfin with no Jellyfin URL, or under Plex with no Plex URL but the
  library's Plex section id set, no longer logs a crash report (#2182).** In that case each
  library scan Cinder asked for, after an import or a subtitle change or from the dashboard's
  "Movie library scan" or "TV library scan" button, logged a `Task ... terminating` crash report.
  The scan now answers `:not_configured` and sends no request: after an import or a subtitle
  change Cinder logs only its `media-server scan failed after importing <file>: :not_configured`
  warning, and a dashboard scan shows "Failed" and logs
  `maintenance scan_tv failed: :not_configured` (or `scan_movies`). A Plex install with neither a
  URL nor the library's section id now gives `:not_configured` too, where it gave the unset
  section.
