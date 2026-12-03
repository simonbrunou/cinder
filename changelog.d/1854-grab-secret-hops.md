### Fixed
- **A Cardigann grab no longer refuses a redirect to another host, or a magnet, only because some
  template of the definition names a secret setting (#1854).** A request or a magnet of the grab
  now carries a secret by reference only when the template that built it names a secret setting
  that holds a value: the row fields for the grab's link and its details page, the `before` block's
  `path` or `inputs` for its request, a selector's own `selector` and `filters` for the link or
  magnet it gives, and `infohash`'s `hash` and `title` for its magnet. A download template that
  names a `.DownloadUri` variable counts as naming one while the row fields name one. A redirect
  is read by its own text: a passkey link's redirect to another host whose URL holds no secret
  value is now followed, and a magnet it names that holds none now comes back, where both were
  `{:cardigann_grab, :secret_host}`. A 307 or 308 that keeps a `before` POST body whose `inputs`
  name a secret setting still goes only to the indexer's own hosts. A magnet that holds no secret
  value, from a selector that names no secret setting, now comes back even when a later selector
  names one, while a magnet that carries a secret is still `:secret_host` and no later selector
  runs. A request or a magnet that holds a secret value still never leaves the indexer's own hosts,
  and a challenged request that carries a secret still has FlareSolverr open the indexer's base URL,
  as does a challenged redirect whose `Location` names no scheme and no host, from a request whose
  URL carries one by reference.
