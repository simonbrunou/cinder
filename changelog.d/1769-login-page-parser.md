### Fixed
- **The download check now looks for a password input on an indexer's page as an HTML parser
  does, unless that parser fails, runs out of time or gets no time, or the page is a 2xx
  page from a Cardigann indexer with no credentials (#1769).** On a 200 answer from the
  indexer, a page whose only password input is written as the text of a `script`, `style`,
  `textarea` or `title` element no longer reads as a login page, the check's sign of rejected
  credentials. A password input after a `<!--` in such an element's text, or after `<!-->` or
  `<!--->`, and one whose type is written with a character reference such as `&#112;assword`,
  now make a 200 page from the indexer a login page, where the check read it as a failed attempt
  before. For a Cardigann indexer with no credentials, a 200 page with a password input is no
  login page (#1855). The parser runs in a separate process under a deadline. When it fails or
  runs out of time, or a Cardigann grab has no time left for it, Cinder reads the page by its
  bytes, as before.
