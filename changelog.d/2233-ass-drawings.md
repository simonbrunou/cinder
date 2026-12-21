### Fixed
- **Subtitle tracks Cinder extracts no longer keep an ASS track's vector drawings (#2233).** A
  drawing such as `{\p1}m 0 0 l 100 0 100 100` came out as a cue of drawing commands, which the
  sidecar kept and a translation sent to LibreTranslate. Cinder now leaves the drawing out and
  keeps any dialogue in the same event. Before a translation it also drops each source cue that is
  only a drawing, a move then more drawing commands, so a translated sidecar holds no such cue.
  Cinder does not rewrite a sidecar written before this release to take its drawings out, and a
  track it rejected for a drawing stays rejected for its file.
