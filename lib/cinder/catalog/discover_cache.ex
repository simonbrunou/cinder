defmodule Cinder.Catalog.DiscoverCache do
  @moduledoc """
  Short-lived TMDB lists for the Discover landing page. One slot per rail and locale.
  The caller runs misses in its own LiveView async tasks.
  """
  use GenServer

  alias Cinder.Catalog.TMDB.HTTP

  @ttl :timer.minutes(5)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil)

  @impl true
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :public, :set])
    {:ok, nil}
  end

  def lookup(rail, locale, fetch) do
    if Application.fetch_env!(:cinder, :tmdb) == HTTP do
      cached({rail, locale}, source(), fetch)
    else
      {:miss, fetch}
    end
  end

  defp cached(key, source, fetch) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(__MODULE__, key) do
      [{^key, ^source, expires, results}] when expires > now ->
        {:hit, results}

      _ ->
        {:miss, fn -> load(key, source, fetch) end}
    end
  rescue
    # The supervisor may be restarting the table owner.
    ArgumentError -> {:miss, fetch}
  end

  defp load(key, source, fetch) do
    result = fetch.()

    with {:ok, [_ | _] = results} <- result,
         ^source <- source() do
      store(key, source, results)
    end

    result
  end

  defp store(key, source, results) do
    expires = System.monotonic_time(:millisecond) + @ttl
    :ets.insert(__MODULE__, {key, source, expires, results})
  rescue
    ArgumentError -> :ok
  end

  defp source do
    config = Application.get_env(:cinder, HTTP, [])
    :crypto.hash(:sha256, :erlang.term_to_binary(config))
  end
end
