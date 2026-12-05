### Internal
- **A parity compare parses each anime episode release title once per parser context (#1974).**
  `Cinder.Indexers.Parity.compare/1` now keeps, for the length of one compare, the result of each
  `AnimeParser.parse/2` call of an anime episode release, keyed by its title and parser context,
  and reuses it when a later replay of the search reads the same pair. Before, each replay
  parsed again every row the search kept. The anime movie's group fill still parses on every
  replay. On a built run of two anime series with 8 aliases each and 15 other searches, with 100
  rows on each query, the compare called the parse 402 times where it called it 81,634 times,
  and did about half the work (1.14 G reductions where it did 2.31 G). Every existing anime
  and parity test passes. A reused parse keeps the UTC year its first parse read, so a compare
  that runs across a new year can read a four-digit number as a year, or not, by the old year.
