### Security
- **`phoenix_live_view` 1.2.14 → 1.2.16 (CVE-2026-144442).** A MEDIUM advisory against
  `phoenix_live_view`, which covers its 1.2 line from 1.2.0-rc.0 up to, but not including, 1.2.16:
  `Phoenix.Component.dynamic_tag/1` checked only that its tag name needed no HTML escaping, so a
  name holding HTML whitespace or a `/` followed by an attribute name could add that attribute,
  such as an `onclick` handler. After the advisory's publication on 2026-12-09, `mix hex.audit`,
  which CI's required `dependency-audit` job runs, failed on a `mix.lock` that held 1.2.14.
