### Fixed
- **With Built-in saved, the setup wizard's Indexers Test badge shows the same colour and reason
  as the Indexers checklist row, once a Test or a save has shown it (#2047).** Before, the badge
  showed the saved indexers' own health, which knows nothing of download clients. Once a
  download client passed its check, an enabled indexer that works or waits out a rate limit, but
  none of a protocol such a client uses, turns the row red with "No usable indexer uses the same
  protocol as a working download client.". The badge beside that row could read OK, or yellow
  with a failing indexer's reason; now it is red with that sentence too. When the row is yellow
  because the only indexers that count wait out a rate limit, the badge read red; now it is
  yellow with the row's reason. With Prowlarr saved, an Indexers Test or a save on `/setup` shows
  Prowlarr's live check on the badge, as before, and `/settings` shows the badge as before.
