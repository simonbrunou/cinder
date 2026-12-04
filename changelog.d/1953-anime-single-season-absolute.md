### Fixed
- **An anime release named by the series' title and a bare episode number, such as
  `[SubsPlease] Cowboy Bebop - 05`, now finds its episode on a series whose only season besides
  specials is season 1, when Cinder holds no absolute numbers from a TMDB absolute episode group
  for it (#1953).** Before, such a series read `Cowboy Bebop - 05`, and a batch named
  `Cowboy Bebop - 01 ~ 26`, as no episode, so the anime search dropped them, and a grab named
  `S01E05` held on Needs mapping when its file was named `Cowboy Bebop - 05`. Cinder now reads
  `Cowboy Bebop - 05` as season 1 episode 5 on such a series, and its anime search also sends the
  series title followed by the number of season 1's earliest wanted episode. On a series with a
  season 2, even one with no episodes listed yet, `Cowboy Bebop - 05` still names an episode only
  through a TMDB absolute episode group.
