### Internal
- **Prowlarr's movie searches and free-text TV search now record which query found each release
  (#1739).** `IndexerSource.Prowlarr.search/1`, and so `search_movie/3`, tags each row
  `[:id_scoped]`, and `search_movie_query/2` and `search_tv_query/2` tag each row `[:free_text]`,
  as the built-in source does. Prowlarr gets the same requests as before. The title guards keep
  and drop the same releases: the IMDb movie guard reads a release with no origin as it reads an
  id-scoped one, the Title.Year guard reads no origin, and the anime searches already gave each
  such release the origin of the query that answered it. In the parity check, on `search_movie/3`,
  Built-in's free-text rows now keep Built-in's order instead of following Prowlarr's indexer
  order (`:order`), and an indexer that answers Prowlarr's id query while Built-in asks it by text
  no longer has its Prowlarr rows capped (`:row_cap`).
