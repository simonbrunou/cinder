### Fixed
- **For an anime series from 1998, the anime search now reads
  `[X] Cowboy Bebop S01 (1998) - 01 ~ 26` and `[X] Cowboy Bebop 1998 S01  - 01 ~ 26` as Cowboy
  Bebop's season 1 episodes 1 to 26 (#1959).** Nyaa.si's definition can turn the batch name
  `[X] Cowboy Bebop (1998) - 01 ~ 26` into the first and `[X] Cowboy Bebop 1998 - 01 ~ 26` into
  the second. Before, Cinder read no episode in either name with `S01`, so the search skipped
  them. `[X] Cowboy Bebop (1998) S01 - 01 ~ 26`, `[X] Cowboy Bebop [1998] S01 - 01 ~ 26`,
  `[X] Cowboy Bebop S01 [1998] - 01 ~ 26` and `[X] Cowboy Bebop S01 (1998) 01-26` now read the
  same way. `[X] Cowboy Bebop S01 (2001) - 01 ~ 26`, `[X] Cowboy Bebop S01 1998 - 01 ~ 26`,
  `[X] Cowboy Bebop (1998) S01 (1998) - 01 ~ 26`, and each of these names for a series whose
  year Cinder does not know, still read as no episode.
