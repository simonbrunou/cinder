### Fixed
- **A restart no longer puts off a due subtitle sweep by a full 12-hour interval (#2115).**
  The sweep that fetches missing subtitles ran its first pass one interval (12 hours by default)
  after each start, so an install restarted more often than that never ran it on its own. Cinder
  now tries to store when each pass started and when it finished, the dashboard's "Find missing
  subtitles" included. After a start, the first pass runs at the later of the last finish plus one
  interval and the last start plus one hour, but no later than one interval after the start and,
  with the default interval, no sooner than 5 minutes. With no stored pass, or when Cinder cannot
  read the stored times, which it logs as a warning, it runs 5 minutes after the start under the
  default interval. Once it has read them, the Activity page's "Last run" for the sweep shows the
  last stored finish again, where it showed "not yet" after a restart until the next pass finished.
