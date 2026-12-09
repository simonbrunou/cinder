### Security
- **Debian's glibc packages `2.41-12+deb13u5` → `2.41-12+deb13u6` and `libdbus-1-3` `1.16.2-2` →
  `1.16.6-0+deb13u1` in the container image (CVE-2026-136270, CVE-2026-143951).** Trivy failed
  `container` on these two HIGH advisories in `libc-bin`, `libc-l10n`, `libc6`, `locales` and
  `libdbus-1-3`, because an image built from the cached runtime layer held the older packages.
  Debian trixie-security ships the fixed versions. `APT_REFRESH` is bumped so the runtime layer's
  `RUN`, which runs `apt-get upgrade` and then `apt-get install`, runs again and installs them.
