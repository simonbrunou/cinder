### Fixed
- **A refused switch to Built-in in `/settings` now also marks the other invalid values of the same
  save (#1822).** Before, the page showed only the refusal, and a field such as "Movies: Min size
  (GB)" holding `-5` stayed unmarked. Now each such field shows its error and opens its group, and
  the error banner reads the refusal, then "Not saved. Check: " and those fields' names. Nothing in
  the form is saved, and the select takes the focus.
