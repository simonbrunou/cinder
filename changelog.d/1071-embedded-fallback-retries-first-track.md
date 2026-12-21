### Fixed
- **One failed extraction no longer leaves a lesser embedded subtitle in place for good while
  OpenSubtitles has no match (#1071).** When OpenSubtitles had no match and the video carried two
  text tracks in the wanted language, such as a regular and an SDH one, a single passing failure on
  the first (a timeout on a busy disk) made Cinder write the second, and later sweeps kept it. For a
  video it can hash, Cinder now records which track an embedded subtitle came from and tries the
  tracks ranked ahead of it again on later sweeps where OpenSubtitles has no match, except a sparse
  one (#2237) and one that failed the timing check (#1072). A sweep whose download fails the timing
  check, or where each match Cinder could use failed it in the last 30 days, leaves that subtitle in
  place (#2232). To fill that same subtitle, this fallback does not extract the track it already
  holds unless that subtitle fails the timing check (#1110).
