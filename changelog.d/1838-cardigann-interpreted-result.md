### Fixed
- **A Cardigann field that reads an earlier `files`, `year`, `imdbid`, `genre`, `details` or
  `download` field's `.Result` now gets that field's value as Prowlarr's parser reads it, except
  for the texts named below (#1838).** Before, it got that field's text after its filters, or its
  default: `{{ if eq .Result.files "1" }}` read `1 file` as not one, and `{{ .Result.details }}`
  read a relative link as the page wrote it. Now `files` and `year` read as a whole number
  (`1 file` reads `1`, a text with no digit `0`), and a text with a `.`, a `,`, a digit outside
  ASCII up to U+FFFF or a number past 2147483647 reads nothing. `imdbid` reads the number its
  first run of ASCII digits writes (`tt0123456` reads `123456`), or nothing past 2147483647, and
  `genre` its words joined with `, ` (`Sci_Fi Action,Action` reads `Sci Fi, Action`). `details`
  and `download` read as a link resolved against the search page's address, and a `download`
  magnet keeps its text, with no blank space around it. A link Cinder cannot read, or one that
  would carry a secret setting from the page's address, as an empty or `#` link can, reads
  nothing. A link that resolves to an http or https address with no host, such as `https:x`
  or `//`, reads that address (`https:x`, and `https://` on an https page), where Prowlarr's
  parser refuses it, or reads it as relative when it names the page's own scheme with no `//`
  after it. The release's own download link, size, categories and date are worked out as before,
  and every other field name keeps its text.
