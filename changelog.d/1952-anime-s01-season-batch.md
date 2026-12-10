### Fixed
- **For Cowboy Bebop, whose season 1 lists 26 episodes, the anime search now reads
  `[Polarwindz] Cowboy Bebop S01 (BD 1080p HEVC Opus)` as those 26 episodes, so it can take that
  batch when all 26 are wanted (#1952).** Nyaa.si's definition can write ` S01 ` into a season
  batch name that holds no episode number, and prod's search got four such names for Cowboy
  Bebop. Before, Cinder read no episode in them, so the search skipped them. With one of the 26
  episodes not wanted, the search still skips such a batch. `[X] Cowboy Bebop S01 (Knockin on
  Heavens Door Movie)`, `[X] Cowboy Bebop S01 (OST)`, `[X] Cowboy Bebop S02 (BD 1080p)`,
  `[X] Cowboy Bebop (1998) S01 (BD 1080p)`, `[X] Cowboy Bebop S01 (2001) (BD 1080p)`,
  `[X] Cowboy Bebop Complete S01 (BD 1080p)`, `[X] Cowboy Bebop S01 Part 1 (BD 1080p)`,
  `[X] Cowboy Bebop S01 EP05 (BD 1080p)`, `[X] Cowboy Bebop S01 (2nd Season) (BD 1080p)` and
  `[X] Cowboy Bebop (BD 1080p)` still read as no episode. So does `[X] Bleach S01 (BD 1080p)`
  when Bleach's season 1 lists more than 100 episodes. The import reads file names as before.
