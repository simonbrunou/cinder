### Fixed
- **The anime episode parser no longer raises an error on a name such as
  `[X] Cowboy Bebop (١٩٩٨) S01E01 [1080p]` or `[X] Cowboy Bebop - ٠١ [1080p]` (#2090).** Before
  this fix, `AnimeParser.parse/2` raised `ArgumentError` on each of those two names for a series
  titled Cowboy Bebop. An anime episode search (`Anime.best_episodes/4`) for a series titled
  Show raised too when its indexer results held `[X] Show - ٠١ [1080p]`; it now picks
  `[X] Show - 01 [1080p]` from the same results.
  `[X] Cowboy Bebop (١٩٩٨) S01E01 [1080p]` now reads `S01E01`, as
  `[X] Cowboy Bebop (aaaa) S01E01 [1080p]` does, and `[X] Cowboy Bebop - ٠١ [1080p]` reads no
  episode and counts as a malformed coordinate, so an import of a lone file named
  `[X] Cowboy Bebop - ٠١ [1080p].mkv` does not guess its episode.
  `[X] Cowboy Bebop OVA ０１ [1080p]`, with full-width digits, now reads the special `OVA 1`, as
  `[X] Cowboy Bebop OVA 01 [1080p]` does.
