### Internal
- **A refused `Cinder.Indexers` write returns no typed API path or settings value that no check
  read, and a Cardigann write refuses an API path unless its type is refused (#1821).**
  `ConfiguredIndexer.drop_refused/1` now takes the typed API path and settings out of a changeset
  that carries an error on its type, such as a create with a missing or unknown type, whatever
  they hold. A Cardigann create keeps the typed settings out of its changeset until the pinned
  copy has checked them, so a create refused on its definition, its priority or its base URL's
  links returns none of them. A Cardigann create, edit or Switch that sets an API path is refused
  on it, tagged `:api_path_type`, unless the write is refused on its type, which drops the API
  path. An edit that sends none still saves on a Cardigann indexer that already stores one. No
  caller sends a missing or unknown type or a Cardigann API path today, and the Cardigann dialog
  reads only the errors of a refused changeset, so no page changes.
