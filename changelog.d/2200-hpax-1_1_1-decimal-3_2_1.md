### Security
- **`hpax` 1.1.0 → 1.1.1 and `decimal` 3.2.0 → 3.2.1 (CVE-2026-129527, CVE-2026-139970,
  CVE-2026-144493, CVE-2026-137152).** Four MEDIUM advisories that osv.dev published on
  2026-12-11. The three against `hpax`, the HPACK header codec of HTTP/2, each cover 1.1.0. They
  report that a never-store header already in the HPACK table leaks its value through the size of
  the encoded block, that a table size the peer picks makes header encoding cost grow with every
  message, and that each dynamic table entry can keep a whole socket read in memory until it is
  evicted or the connection closes. The one against `decimal` 3.2.0 reports a `SystemLimitError`
  and CPU exhaustion in `Decimal.parse/1` on a long run of fraction zeros. Both packages come in
  through other dependencies. Once osv.dev published the advisories, `mix hex.audit`, which CI's
  `dependency-audit` job runs, failed on a `mix.lock` that held the old releases.
