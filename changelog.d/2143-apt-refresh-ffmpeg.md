### Security
- **Debian's FFmpeg packages go from `7:7.1.5-0+deb13u1` to `7:7.1.6-0+deb13u1` in the container
  image (#2143).** Trivy failed the nightly scan of the image built from `main` on 2026-12-06 on
  46 advisories, CVE-2026-135736 rated CRITICAL and 45 rated HIGH, which #2143 lists. Each one
  was reported on `ffmpeg`, `libavcodec61`, `libavdevice61`, `libavfilter10`, `libavformat61`,
  `libavutil59`, `libpostproc58`, `libswresample5` and `libswscale8`, which that image held at the
  older version. Debian trixie-security ships the fixed version. `APT_REFRESH` is bumped so the
  runtime layer rebuilds and its `apt-get install` installs these packages again.
