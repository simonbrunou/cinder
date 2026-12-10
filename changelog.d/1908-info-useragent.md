### Added
- **An `info_useragent` setting no longer makes its Cardigann definition read as not supported
  (#1908).** At Prowlarr/Indexers `56b20b19`, 17 cookie-login definitions declare it, such as
  TurkTorrent's, and now load. Each also has a User-Agent field. With FlareSolverr off, their
  search requests to the site's own addresses send the User-Agent you saved there, in place of
  Cinder's own. The form shows nothing for the `info_useragent` setting itself, since none of the
  17 gives it a label. The loader raised its revision to 16.
