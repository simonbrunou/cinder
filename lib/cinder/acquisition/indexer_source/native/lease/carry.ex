defmodule Cinder.Acquisition.IndexerSource.Native.Lease.Carry do
  @moduledoc """
  Owns the table where each named `Cinder.Acquisition.IndexerSource.Native.Lease` keeps its
  holders and spacing, so the lease process its supervisor restarts reads them back (#1771). A
  supervised child of `Cinder.Application`, started before the lease. It does nothing but own
  the table, so a crash of the lease leaves the table in place.

  The table is a public ETS set named after this module, with one row per lease name. The lease
  module alone reads and writes it.
  """
  use GenServer

  @doc "Starts the owner and creates the table."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The table's name."
  @spec table() :: atom()
  def table, do: __MODULE__

  @impl true
  def init(nil) do
    :ets.new(table(), [:named_table, :public, :set])
    {:ok, nil}
  end
end
