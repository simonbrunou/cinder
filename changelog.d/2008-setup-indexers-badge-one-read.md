### Fixed
- **With Built-in saved, once a Test or a save has shown the setup wizard's Indexers Test badge,
  the badge and the Indexers checklist row come from one read of the saved indexers (#2008).**
  Before, an indexer Test that finished while `/setup` recomputed its checklist could show the
  row green beside the badge's old red reason, until that Test's finish reached the page. The
  badge now also follows a click on "Finish setup" and on each other Test button, read with the
  row. With Prowlarr saved, the badge keeps the page's last indexer check.
