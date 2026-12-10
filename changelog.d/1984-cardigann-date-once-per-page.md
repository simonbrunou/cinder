### Internal
- **`Cardigann.Rows.read/8` reads each distinct row date text of a page once (#1984).** A row's
  `date` field, the `dateheaders` header and the `fuzzytime` filter in a row field's or the
  header's filters, `.Result` rounds included, keep `DotnetDate.from_unknown/2`'s answer per text,
  `:error` included, for the rest of that page read. Rows that share a text, such as a JSON
  `..date` read from each row's parent object or one header over many rows, now cost one read of
  it where they cost one or more per row that read it. The preprocessing filters and the JSON row
  count still read their text per call. Each row's date stays as it was, and the next page, query
  or search reads its texts again against its own clock. In a probe, a search whose 1,000 JSON
  rows share one 64 KiB `..date` cost about 1,289M reductions and 54 s before, and about 5.8M and
  0.2 s now.
