### Fixed
- **A Cardigann indexer whose `post`, `get` or `form` login reads an empty password setting no
  longer sends that login to the site (#1909).** A password setting is empty when its value, or the
  definition's default when no value is stored, is blank or only blank space; the check covers each
  `password`-type setting that the definition's `login` block reads. Before, a search, Test or grab
  sent the login with an empty password, unless the site first showed a captcha with no answer, and
  each login sent was a failed login on the site, which can lock the account. Now it sends no
  request for that login, the indexer's state reads "Password missing: enter it in Settings", and a
  Test reads "Password missing". As after a refused login, the indexer then gets no search request
  and its grabs fail, until you save its password in its Edit dialog in `/settings` or a Test
  passes. An indexer that holds cookies from an earlier login keeps using them, and stops only once
  a page asks it to log in again. A `cookie` login is unchanged.
