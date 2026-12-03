### Fixed
- **An Edit that starts the indexer's Test now queues that Test while another Test of the indexer
  still runs, unless the save carries a captcha answer (#1807).** Such an Edit saves an enabled
  indexer and changes what its Test sends, such as its base URL or API key. The queued Test
  starts once the running Test ends, unless Cinder restarts first. After the save, the line under
  the indexers table reads "<name> saved: its Test starts once the running Test ends." Before,
  that save started no Test, so the new settings stayed untested until you pressed Test. A save
  that carries a captcha answer still asks you to save again once the running Test ends.
