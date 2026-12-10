### Added
- **A Cardigann selector that sets both `remove` and `case` no longer makes its definition read as
  not supported, so metaltracker's definition loads (#1904).** A search field, on an HTML or an
  XML page, picks its `case` key once the descendants its `remove` selectors match are gone, as
  Prowlarr does: a key that matched only inside them no longer matches, and a `:contains()` key
  reads the text that is left. When `remove` matches no descendant of the field's element, the key
  matches as it does without `remove`. When it does, a key sees nothing outside the row, where
  Prowlarr's sees the whole page. The loader raised its revision to 15.
