### Internal
- **`Books.get_work_for_detail/1` skips work identifiers and edition credits (#2303).**
  `BookDetailLive.mount/3` and `reload/1` use it to fetch the work.
