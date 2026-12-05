### Fixed
- **A Cardigann grab from an indexer with no credentials no longer reads a 2xx page with a password
  input as rejected credentials (#1855).** Such an indexer's definition has no `login` block,
  and none of its stored secret settings holds a value that is not blank and differs from the
  setting's default. A public tracker can show a login form in a sidebar on every page. Before,
  Cinder recorded rejected credentials on such an indexer when its `before` answer or the link
  of a definition with no `download` block answered that page with a 2xx. It did too when the
  details page did and the definition reads an info hash from it, or the page gave no link,
  or its link answered the same page. Now the grab answers what it answers for the same page
  without the form, such as no link, no info hash or a challenge page, each a capped retry, or
  the magnet or file a later step finds. A login redirect, a 401 from the indexer and a 403 page
  with a password input still read as rejected credentials, and so does a 2xx login page for an
  indexer with a `login` block or a stored secret value that is not blank and differs from the
  setting's default.
