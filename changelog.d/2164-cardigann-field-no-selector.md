### Fixed
- **On an HTML or XML search page, a Cardigann field with neither `selector` nor `text` now reads
  its row, as Prowlarr's does (#2164).** Such a field reads the row element as a selector field
  reads the element it matched: its text, or its `attribute`, with its `remove` and `case`
  applied to the row. Before, it read nothing. On an HTML page whose definition writes a required
  `title` this way, such as one whose preprocessing filters turn the page's JSON into rows, the
  search found no release and reported the indexer as asked. On an HTML page, such fields whose
  `attribute`, `remove` and `case` keys match share one read of the row, where one read per field
  could pass the parser worker's answer cap on a page of several hundred large rows.
