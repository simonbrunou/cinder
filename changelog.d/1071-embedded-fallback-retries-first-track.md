### Fixed
- **One failed extraction no longer leaves a lesser embedded subtitle in place for good (#1071).**
  When OpenSubtitles had no match and the video carried two text tracks in the wanted language, such
  as a regular and an SDH one, a single passing failure on the first (a timeout on a busy disk) made
  Cinder write the second, and later sweeps kept it. For a video it can hash, Cinder now records
  which track an embedded subtitle came from and tries the tracks ranked ahead of it, except a
  sparse one (#2237), again on later sweeps. To fill that same subtitle, this fallback does not
  extract the track it already holds unless that subtitle fails the timing check (#1110).
