### Internal
- **`DotnetDate.from_unknown/2` reads a date text only up to 64 KiB once trimmed (#1919).** A
  longer text is `:error` before any pattern runs, where Prowlarr's `DateTimeUtil.FromUnknown`
  checks no length. A value that reaches `from_unknown/2` past that bound reads as any date it
  cannot read: a `date` field's value leaves the row with no date of its own, a `dateheaders`
  header's value drops its rows that have no date of their own, and the `fuzzytime` filter
  fails. In a probe, 4 MiB of `q`, of `1 hour ago ` and of `T1:11 ` cost `from_unknown/2` 84M
  to 155M reductions before and about 4.2M now.
