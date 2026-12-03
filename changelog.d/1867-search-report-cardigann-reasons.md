### Fixed
- **The manual-search panels now name the reason a Cardigann indexer failed (#1867).** The "Not
  every indexer answered" line showed only the indexer's name when a Cardigann indexer failed on
  its page parser, a regular expression or filter limit, a forbidden address, a credential bound
  for another host, too many redirects, an error in its definition, a JSON or XML answer Cinder
  could not use, a Cloudflare or DDoS-Guard challenge, or its FlareSolverr step. It now gives
  each of these a short reason in parentheses, such as "YggTorrent (blocked by a Cloudflare or
  DDoS-Guard challenge)", in English and French.
