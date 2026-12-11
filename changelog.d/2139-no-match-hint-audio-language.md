### Fixed
- **The No match hint on `/activity` and My requests now names the audio language rule
  (#2139).** A movie parked at No match because its strict audio language pick left no release
  was told "No release matched your size/quality rules yet.", though that pick, not size or
  quality, had left it with no release. In English, the hint for a movie at No match now reads
  "No release matched your size, quality or audio language rules yet.", followed as before by
  "Open it to retry or adjust." or, for a requester who is not an admin on My requests, "An
  admin can retry it." The French hint names the same three rules.
