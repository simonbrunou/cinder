### Fixed
- **A downloaded anime batch such as `[YakuboEncodes] Cowboy Bebop - 01 ~ 26 + Movie` no longer
  holds on Needs mapping for its film file, such as
  `[YakuboEncodes] Cowboy Bebop - Movie [BD 1080p].mkv`, once each episode it was grabbed for has
  its file (#2110).** Before, that film file held the whole download on `/activity`. Now the
  import skips it and imports the episodes, and so it does for
  `Cowboy.Bebop.The.Movie.2001.1080p.BluRay.x264.mkv`,
  `[X] Gekijouban Cowboy Bebop [BD 1080p].mkv` and
  `Movie/[YakuboEncodes] Cowboy Bebop Tengoku no Tobira [BD 1080p].mkv`. The import puts the
  skipped film file nowhere. A download already held for such a file imports after
  **Retry import**. `junk.mkv`, `Movie/junk.mkv`,
  `[YakuboEncodes] Cowboy Bebop - Extras [BD 1080p].mkv` and
  `[YakuboEncodes] Other Show - Movie [BD 1080p].mkv` still hold the download, and so does the film
  file of a batch with no file for one of its episodes. A download grabbed for one episode that
  holds only `[YakuboEncodes] Cowboy Bebop - Movie [BD 1080p].mkv` still imports that file as the
  episode, as before.
