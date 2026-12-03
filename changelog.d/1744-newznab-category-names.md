### Fixed
- **Built-in search now asks a Newznab or Torznab indexer that lists a standard category under
  its own id, such as `<category id="5000" name="TV"><subcat id="5999" name="Anime"/></category>`
  for a search scoped to TV/Anime (5070), once Cinder has fetched its caps again and when they
  take that search's parameters, and sends it that id (#1744).** Cinder now maps each category
  an indexer's caps list to a standard one by its name first, then by its id, as Prowlarr does,
  and asks an indexer when a listed category maps into the search's scope and its caps take
  that search's parameters. That indexer, when its `search` mode takes `q`, gets a `cat` with
  `5999` in it for a search scoped to TV/Anime. One that lists only `Movies`, under id 10000,
  and takes `q` gets `cat=10000` for a title search scoped to Movies (2000). Before, Cinder
  matched categories by id only and asked neither indexer those searches. A name now beats an id:
  a category listed as `TV` under id 2000 maps to TV, so it counts for a search scoped to TV
  (5000), where a request that carries a `cat` puts `2000` in it, and it no longer counts for
  a search scoped to Movies. The indexer Test scopes its search the same way. When the caps
  Cinder stored before this change list category ids, Cinder fetches them again before it next
  plans a search for that indexer, and while that fetch fails the indexer is not searched.
