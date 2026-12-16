### Fixed
- **After a TMDB refresh, an IMDb search for Class Reunion can match
  `Tas.pas.change.2025.FRENCH.1080p.WEB.H.264-FW`.**
  For releases found by IMDb ID, Cinder also checks the French movie's original title when TMDB
  supplies it, even alongside a different French translation. With no French title translation
  stored, the French movie page shows the original when available. Open an existing movie's
  detail page to refresh its metadata.
  If a title refresh reorders an open movie search, Cinder ignores a delayed Grab click from
  the old list. Select the release again in the refreshed list.
