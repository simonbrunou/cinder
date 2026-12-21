### Fixed
- **An OpenSubtitles match by ID whose cues leave part of a video holding several episodes empty,
  such as one for the first half of `S01E01-E02`, is no longer saved as that video's subtitle
  (#2236).** Cinder searched for one episode at a time and saved an ID match for it as the subtitle
  of the whole file, so the rest of the file could have none. Cinder now fetches such a file once
  for all the episodes whose entries point at it, on import and on each sweep. A hash match listed
  under any of them is used with no such check. An ID match is saved only when it covers the file:
  the video's length is cut into two equal parts per episode, and at least one cue must start in
  each. When the match leaves a part empty, or `ffprobe` gives no length to check it against, a
  missing subtitle is looked for in the video's tracks and in the subtitle files beside it, as when
  OpenSubtitles has no match. Once Cinder has stored a refusal, it does not download that match for
  that video and language again for 30 days, and while three hold it downloads no ID match for them.
- **The new check does not remove a subtitle that an earlier version saved for one episode of such
  a file (#2236).** No ID match replaces it. A hash match can, and so can one of the video's own
  subtitle tracks. To have Cinder look again, delete the subtitle file: the next sweep treats it as
  missing. If that finds neither a match it can use nor a local source, the video has no subtitle
  file in that language.
