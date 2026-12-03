### Fixed
- **A Cardigann site whose search answers XML now reads an RSS feed of about 9,000 items that
  fills the 2 MiB answer cap (#1870).** Cinder ran the definition's selectors on such an answer
  with Floki, which built a tree of its own of the whole answer for a rows selector such as
  `rss > channel > item`. On such a feed, that tree could push the search past its memory cap,
  and the indexer failed as crashed. Cinder now runs those selectors itself on the elements it
  reads once from the answer, and the same feed reads its 1,000 rows at half that cap. On every
  selector and answer the tests compare, it matches the elements Floki matched.
