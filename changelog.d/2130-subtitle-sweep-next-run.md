### Fixed
- **The Activity page's "Next" for the subtitle sweep now shows when its armed pass runs, on a
  page loaded once the sweep has armed one (#2130).** The "Find missing subtitles" row under
  "Background sweeps" showed the last run plus one interval. With the default 12-hour interval,
  after a restart whose last stored finish was more than one interval old, it read "due now"
  until the first pass returned, while that pass waited up to 5 minutes to start, or up to 1
  hour when the restart had cut a later pass short. After the dashboard's "Find missing
  subtitles" ran, it read "in 11h" while the pass armed at start could be minutes away, and after
  a start with no stored pass it read "on schedule". A page loaded once the sweep has armed a
  pass now shows the time of that pass, armed at the sweep's start or after its last scheduled
  pass, and "due now" while that pass runs. The page still reads the row once, when it loads.
  The other sweeps' rows are unchanged.
