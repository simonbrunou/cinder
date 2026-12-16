### Security
- **`phoenix_live_view` 1.2.16 → 1.2.18 (CVE-2026-134907, CVE-2026-147458, CVE-2026-144882).**
  The required `mix hex.audit` check failed on 1.2.16. It reported three advisories covering
  resource use during uploads (high), session hooks (medium) and shutdown during navigation (low).
  The check passed with 1.2.18 in `mix.lock`.
- **Debian `login.defs` and `passwd` in the container image (CVE-2026-150246).** The container
  check flagged version `1:4.17.4-2+deb13u1` of both packages in a cached layer. The Dockerfile
  refreshes that layer so `apt-get upgrade` can install `1:4.17.5-0+deb13u1` or later.
