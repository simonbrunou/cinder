### Fixed
- **An NZB download link that answers HTTP 200 with an NZB cut short before its closing `nzb` tag
  no longer reaches SABnzbd or NZBGet (#1763).** Cinder handles it as it handles a plain body that
  is neither an NZB nor a torrent, also when the answer says it is an HTML page, and an empty
  `<nzb/>` the same way. Cinder looks only for the closing tag after the opening one, so an XML
  error between them, such as a stray `&`, does not stop an NZB that has its closing tag.
