### Security
- **The `Last message:` line of a page's crash report now hides a bracketed form field whose name
  `:filter_parameters` lists, such as `user[password]` or an indexer's `secrets[1][api_key]`
  (#1851).** When a page process crashed while it handled a form submit or change, the
  `GenServer ... terminating` error in the server log printed the event's fields as one encoded
  string. Phoenix's filter hid that string only when it held a listed name followed by `=`, such
  as `password=`, so a secret typed into a bracketed field was printed. That line now prints the
  fields decoded, filtered by the same `config :phoenix, :filter_parameters` rule as Phoenix's own
  event log line: each field whose name contains a listed name, or whose value holds one followed
  by `=`, prints `[FILTERED]`. When any field cannot be decoded, the whole value prints as
  `[FILTERED]`. A crash in a handler that has no clause for the fields still prints them in the
  report's stack trace (#2007).
