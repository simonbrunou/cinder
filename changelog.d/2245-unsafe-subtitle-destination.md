### Fixed
- **Cinder skips an OpenSubtitles download when it cannot check the destination or finds a
  symlink (#2245).** Replacing a subtitle Cinder managed with a symlink could spend a download
  on every sweep. Cinder leaves the link alone and checks the destination again on the next fetch.
