### Internal
- **The indexer definitions code loads the modules whose atoms a stored term can hold before it
  decodes the term (#1841).** `Definitions.decode_detail/1` (a load result's `detail`) loads
  `Loader` and `LoadCheck`, `Definitions.decode_hold/1` (a pin's `hold`) loads `Hold`, `Loader`
  and `LoadCheck`, and `UpdateRun.error/1` (a failed update run's `error`) loads `Source`,
  `Archive` and `Updater`, each before `:erlang.binary_to_term/2` with `[:safe]`. Before, in a VM
  that loads a module on its first call, such as the dev app or `mix run`,
  `Definitions.picker/0` raised `ArgumentError` on a stored not-supported result that held an
  atom not in the VM's atom table yet, such as `:result_template` before any module that names
  it had loaded. A term that holds an atom not in the atom table after those loads still raises.
