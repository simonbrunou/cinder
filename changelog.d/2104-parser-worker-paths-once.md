### Internal
- **The parser worker's paths are kept once computed (#2104).**
  `Cinder.Indexers.ParserWorker.command_args/1` builds the `erl` command line of each parser
  worker. It now keeps the `erl` path, the boot file arguments and the `-pa` paths in
  `:persistent_term`, and asks the code server for the system root and the `elixir`, `lazy_html`
  and `cinder` library folders only when it finds none kept: on the first `command_args/1` or
  `erl_path/0` call of the VM, and on each call that starts before that first one has kept them.
  The command line itself is unchanged.
