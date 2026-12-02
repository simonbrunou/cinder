### Changed
- **A Built-in Newznab or Torznab indexer that rejects the API key or reports a request limit
  with an HTTP 502, 503, 504 or 408 status is no longer asked again 2 s later (#1759).** Such an
  answer's body is an XML document, with no document type declaration, whose root is an
  `<error>` element with code 100, 101, 102 or 910, or with code 500 or 501 and a description
  holding "limit" in any case. On a search, a caps fetch and the indexer's Test, Cinder now takes
  that first answer as it is: it tries to record the rejected credentials, or a limit backoff
  that ends at the answer's `Retry-After` when Cinder can read it, else at its "Retry in N
  minutes", else 1 hour later, clamped between 1 minute and 24 hours. Before, such an answer was
  retried as any other answer with these statuses was, and Cinder never recorded the first
  answer. Every other answer with one of these statuses still gets the one retry it got before.
