### Internal
- **Fewer queries for TV search profiles (#2272).** `ManualSearchComponent.search_context/1`
  and `start_search/1`, `EpisodeSearch.manual_search_episodes/3` and `TvPoller.search_series/2`
  use `MediaProfile.summary/1` to determine the effective profile without checking for a TMDB
  absolute episode group.
