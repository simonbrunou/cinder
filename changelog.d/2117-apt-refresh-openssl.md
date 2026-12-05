### Security
- **Debian's OpenSSL packages `3.5.9-1~deb13u1` → `3.5.10-1~deb13u1` in the container image
  (CVE-2026-107494, CVE-2026-124709).** Trivy failed `container` on these two HIGH advisories in
  `libssl3t64`, `openssl` and `openssl-provider-legacy`, because an image built from the cached
  runtime layer held the older packages. Debian trixie-security ships the fixed version.
  `APT_REFRESH` is bumped so the layer's `apt-get upgrade` runs again.
