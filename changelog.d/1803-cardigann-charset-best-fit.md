### Fixed
- **A Cardigann indexer whose definition names a legacy charset now gets a letter its charset
  lacks in a search input's value as Prowlarr sends it, such as `e` for `é` in `windows-1251`
  (#1803).** Cinder wrote `?` for each such letter in an input, so a search for `Дюна é` on a
  definition whose input `q` carries the keywords went out as `q=%C4%FE%ED%E0%20%3F` and now
  goes out as `q=%C4%FE%ED%E0%20e`. A letter that .NET 8 writes no near letter for, such as
  `沙`, still goes out as `?`. Cinder's nine legacy charsets now hold the tables .NET 8 reads,
  both ways: a byte that the Unicode mapping files leave undefined now reads as the character
  .NET reads, where Cinder read U+FFFD. That character is a C1 control, such as U+0098 for
  0x98 in `windows-1251`, a private-use character, such as U+F895 for 0xFC in `windows-1255`,
  or U+05BA for 0xCA in `windows-1255`.
  That holds for a Cardigann page and for a Newznab or Torznab answer whose XML declaration
  names one of those charsets.
