### Fixed
- **A Newznab or Torznab answer is no longer refused as a bad response because its XML
  declaration names ISO-8859-1 or one of eight other legacy charsets (#1754).** Cinder now
  decodes a Built-in Newznab or Torznab indexer's search answer and `t=caps` answer, and a
  download link's answer that is no NZB and no torrent, which Cinder checks on a grab from
  the Prowlarr source or a Built-in indexer, when its XML declaration names `windows-1250`,
  `windows-1251`, `windows-1252`, `windows-1255`, `windows-1256`, `windows-874`, `tis-620`,
  `ISO-8859-1` or `ISO-8859-2`, in any letter case, in the answer's first 1,024 bytes, and then
  reads it as before. Before, such an answer did not parse, even when every byte was ASCII: a
  search answer gave no results, the caps fetch and so the indexer's Test failed, and a grab's
  `<error>` answer on HTTP 200 lost its class, so a rejected API key from the indexer read
  as a bad download file. Only the declaration names the charset: the `Content-Type` header's
  charset is not read. An answer with no declaration, a UTF-8 one, or one that names another
  charset, such as `latin1`, still does not parse when it holds a byte that is not UTF-8. The
  4 MiB answer cap still measures each answer before its charset is decoded.
