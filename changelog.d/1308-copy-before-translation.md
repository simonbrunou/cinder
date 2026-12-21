### Fixed
- **With a LibreTranslate URL set, when OpenSubtitles has no match for a missing subtitle and no
  embedded track in the wanted language passes the timing check, Cinder now fills it by copying a
  subtitle file in that language beside the video that it can use, such as `Movie.fre.srt` for
  French, before it tries to translate the video's default subtitle track (#1308).** When
  OpenSubtitles has no match for a missing subtitle and no embedded track in the wanted language
  passes the timing check, Cinder can translate the video's default subtitle track, or copy a
  subtitle file in that language saved under another name. With a LibreTranslate URL set, Cinder
  tried the default track first. When that track was in another language, parsed and passed the
  timing check, Cinder did not look at such a file: the subtitle became a machine translation, and
  when LibreTranslate failed Cinder wrote none. Cinder now looks for a file to copy first, with the
  same rules as before: it never takes a forced file, prefers a file with no SDH, CC or HI flag, and
  passes over one it cannot read or that fails the timing check. When it copies a file, it does not
  extract the default track to translate it for that subtitle and does not call LibreTranslate for
  it. Only when it copies none does it try to translate the first default track that is neither
  forced nor sparse (#2237), or a subtitle file in another language when it cannot use that track,
  as before, or when that file has more than twice the track's cues, not counting the file's cues
  that are only a drawing (#2232). This change does not replace a subtitle Cinder translated earlier
  while such a file sat beside the video.
