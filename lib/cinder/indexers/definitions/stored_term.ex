defmodule Cinder.Indexers.Definitions.StoredTerm do
  @moduledoc """
  Reads a column that holds `:erlang.term_to_binary/1` output Cinder wrote (#1841):
  `Cinder.Indexers.Definitions.LoadResult`'s `detail`, `Cinder.Indexers.Definitions.Pin`'s
  `hold` and `Cinder.Indexers.Definitions.UpdateRun`'s `error`.

  `:erlang.binary_to_term/2` with `[:safe]` refuses an atom that is not in the VM's atom table
  yet. A module adds the atoms it names to that table when it loads, and a VM in interactive
  mode, such as the dev app or `mix run`, loads a module on its first call. So `decode/2` first
  loads each module its caller names, the modules whose atoms the column can hold, then decodes
  with `[:safe]`, which still refuses an atom that is not in the table.
  """

  @doc "Loads each of `modules`, then decodes `bytes` with `[:safe]`."
  @spec decode(binary(), [module()]) :: term()
  def decode(bytes, modules) do
    Enum.each(modules, &Code.ensure_loaded!/1)
    :erlang.binary_to_term(bytes, [:safe])
  end
end
