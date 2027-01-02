### Fixed
- **After a new OpenSubtitles ID download for a single TV episode passes timing validation,
  Cinder checks for a title card naming a different episode (#2312).** It looks for just one
  uppercase cue on a single line
  in the first five minutes, with a gap of at least ten seconds to a cue on each side. The
  line must have at least eight characters and a space. Cinder skips the match if the card
  identifies exactly one episode in the series and differs from the video's known episode
  title in that language. This check leaves hash matches and existing subtitles alone.
