### Security
- **`yaml_elixir` 2.12.2 → 2.13.0 (CVE-2026-140436).** A MEDIUM advisory against yaml_elixir
  before 2.13.0: `YamlElixir.Mapper` rebuilt an anchored sequence or mapping once for each
  alias of it, so a short YAML document with nested anchors and aliases could exhaust the
  memory of the node. 2.13.0 stops a conversion with an error once it passes its `:max_nodes`
  limit, which `:infinity` turns off. Cinder's code under `lib/` never calls `YamlElixir`:
  the Cardigann definition loader reads a definition with yamerl directly and refuses one that
  holds an anchor or an alias. The advisory also failed the `mix hex.audit` CI check on `main`.
