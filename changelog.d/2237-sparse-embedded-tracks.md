### Fixed
- **When OpenSubtitles has no match, Cinder no longer writes or translates a sparse embedded
  subtitle track: one with fewer than 200 cues and fewer than a tenth of the cues of the video's
  longest text track, when that longest track has at least 200 (#2237).** Such a track can hold only
  the on-screen signs, for example a French track of 2 cues beside an English one of 500. Cinder
  could save it as `Movie.fr.srt`, and then did not translate the full English track, or translate
  it when it was the video's default track. For a missing subtitle, Cinder now goes on to the next
  track in that language, then to a subtitle file in that language beside the video. With
  LibreTranslate set up, it then tries to translate the first default track that is neither forced
  nor sparse, or a subtitle file in another language when it cannot use that track or that file has
  more than twice the track's cues, not counting the file's cues that are only a drawing (#2232).
  When none of these gives a subtitle, Cinder writes none, and players can still show the track
  inside the video. Cinder counts a track's cues as its subtitle packets, and a track it could not
  count is never sparse. This change does not remove a subtitle written earlier from a sparse track.
  To have Cinder look for it again, delete that file: the next sweep treats it as missing.
