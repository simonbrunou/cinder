### Internal
- **`Cinder.Indexers.ParserWorker.open/3` starts one parser worker for a Cardigann HTML page
  whose field selectors read an earlier field's `.Result` value, and `query/2` asks that worker
  each later round (#1903).** `Cardigann.Rows` calls them where it called `run/3` once per round,
  so the worker parses the page's text once, not once per round. The holder process that
  `open/3` spawns kills the worker with its process group once the page's budget runs out,
  between rounds too, on `close/1`, and when the process that called `open/3` exits. It reads the
  worker's resident memory against its cap the whole time, and gives each answer the whole output
  cap.
