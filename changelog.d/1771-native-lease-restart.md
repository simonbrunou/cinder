### Internal
- **A restart of `IndexerSource.Native.Lease` keeps each indexer's slot holder and spacing, when
  it can read them back (#1771).** Before, the lease process that `Cinder.Supervisor` started
  after a crash held no slots: it granted the next request to an indexer at once, while a request
  the old process had granted could still be running, and with no spacing after a request that
  had ended. Now the new process reads each indexer's holder and next free start from the table
  of a new supervised `IndexerSource.Native.Lease.Carry`, so the next request waits for that
  holder's release or death, then for the spacing. Requests still waiting in the old process are
  not carried: each reports its indexer skipped by the deadline, as before. Carried state the new
  process cannot read leaves it empty, with a warning.
