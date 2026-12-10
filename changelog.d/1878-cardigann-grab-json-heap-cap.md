### Fixed
- **A Cardigann grab runs each filter chain that holds `jsonjoinarray` in a process of its own
  under the search processes' heap cap (#1878).** The grab runs in the process that started it,
  such as a detail page, `UpgradeHunter` or a poller, which has no heap cap. Before, a
  `jsonjoinarray` there decoded a details page value of about 2 MB in that process, and the
  process peaked at about 101 MiB on a value of empty JSON objects. Under a heap cap of its own,
  the cap killed it. That decode now runs under `Native.max_heap_size/0` in a process that ends
  with the grab's caller, and the caller stays alive. A chain the cap kills reads as a chain
  past its output cap: `{:cardigann_grab, :filter_output_cap}`, retried as capped, for an
  `infohash` chain, and for a `download.selectors` chain when no later selector gives a link;
  `{:cardigann_grab, :login_failed}` for a selector input of the login the grab runs. A chain
  with no `jsonjoinarray` runs in the grab's process as before. A search, the per-indexer Test
  and the captcha load keep their own heap cap and their answers.
