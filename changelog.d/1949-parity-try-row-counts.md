### Internal
- **A parity report now prints, on a covered indexer's line in each try whose calls pair up, how
  many of that indexer's rows each side has left to compare, whether or not those rows differ
  (#1949).** `Cinder.Indexers.Parity.Text` adds the counts to the indexer's existing try line, for
  example `Bravo (#2): covered, Prowlarr 0 rows, Native 0 rows`, so a try where neither side has a
  row of an indexer left to compare reads apart from one where both have the same rows. Each count
  is the sum over the try's calls where both sides returned rows, counted as a row difference
  counts them: after the timing cut, without the rows of an indexer Native did not ask in that
  call, with no known difference applied, and with each Prowlarr row that carries both query
  origins making the copies of one Native link of its title and size count once.
  An indexer that is not covered in the try, and a try whose two sides' calls do not pair up, print
  no count. Before, a covered indexer's try line read `Bravo (#2): covered` alone.
