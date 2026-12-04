### Fixed
- **A Newznab error answer over 4 MiB, and within the download's size cap, from a download link
  is now handled as the same error in a shorter answer, when only blank space follows the error in
  its first 4 MiB, unless Cinder reads the answer as a login page first (#1767).** A
  gzip-compressed answer counts by its decompressed size, against both limits. Before, Cinder read
  no Newznab error in an answer over 4 MiB. On HTTP 200 such an answer could then block the
  release as a bad download file whatever its error said, and Prowlarr's "Indexer is disabled
  till" on HTTP 429 from Prowlarr's own address held the grab as a limit, with no strike, where a
  shorter one counts as a failed attempt.
