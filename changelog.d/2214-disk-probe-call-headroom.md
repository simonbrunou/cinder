### Internal
- **The free-space probe's caller headroom is an app env key (#2214).**
  When `Cinder.Disk.CommandProbe.run/2` sends a probe to its owner, it waits for the reply for
  the probe timeout plus `:disk_probe_call_headroom`, read at that call, and 1,000 ms when the key
  is unset, the fixed value it used before. No shipped config sets the key, so the probe's
  deadlines are unchanged. The test config sets it to 10,000 ms.
