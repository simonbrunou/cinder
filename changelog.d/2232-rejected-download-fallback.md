### Fixed
- **A subtitle downloaded from OpenSubtitles that fails the timing check no longer keeps Cinder from
  trying a local source for a missing subtitle, and once Cinder has stored the rejection it is not
  downloaded again for 30 days (#2232).** Such a download, an HTML error page for example, ended the
  fetch for that language. Cinder wrote no subtitle, even with a usable track in the video or a
  usable subtitle file beside it, and later sweeps could download the same file again. Now, when the
  subtitle is missing, the same fetch tries what it tries when OpenSubtitles has no match: an
  embedded track in that language, a subtitle file in that language beside the video, then, with a
  LibreTranslate URL set, a translation. The rejection leaves a subtitle that is already there as it
  is. The 30 days hold for every video and language, and start again only when the file fails the
  check again. When the search lists another result Cinder can use, a later sweep can download that
  one, and it can replace the embedded, copied or translated subtitle if it passes the check. The
  log line `failed validation` now says what was wrong with the file, without its text.
- **When Cinder counted the cues of the video's default subtitle track, and a usable subtitle file
  in another language beside the video has more than twice as many, a translation now comes from
  that file (#2232).** With a default French track of 95 cues and a `Movie.fr.srt` of 1,899, Cinder
  could translate the 95 cues and save them as the English subtitle. Cues of that file that are only
  a drawing (#2233) do not count. A file is usable when it is not forced, passes the timing check
  and parses. When Cinder could not count the track's cues, it still tries the track first.
- **A subtitle that you place beside a video while Cinder downloads, extracts, copies or translates
  one to fill a missing one is no longer replaced by it (#2232).** The new subtitle could be written
  over a file that appeared after Cinder last looked for one. It could also be written over a file
  already there in a language Cinder does not manage, when a check that looks for it failed on a
  disk error. Cinder no longer writes that subtitle over either file. In a language Cinder already
  manages for the video, another source in the same fetch, or a later fetch, can still replace the
  file you placed.
- **A subtitle language listed twice in Settings, such as `fr, FR`, is now searched at most once per
  fetch (#2232).** Each entry could run its own search and download a file of its own.
