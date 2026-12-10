### Internal
- **Cardigann `search.preprocessingfilters` no longer skip an HTML or XML search page over 64 KiB
  (#1902).** The chain runs on the decoded page under a byte budget of one more than its filter
  count times the larger of the decoded page's size and 64 KiB. A `re_replace` in it ends once
  its runs would check more than (64 KiB)², 4,294,967,296 bytes, of its input's UTF-8, since
  Erlang's `:re` checks the text from where each run starts to the text's end. The page then
  reads as partial `:regex_limit`, with no backoff. Every other filter chain keeps its 64 KiB
  budget and runs its `re_replace` with no such bound.
