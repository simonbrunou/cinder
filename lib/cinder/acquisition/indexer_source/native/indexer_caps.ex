defmodule Cinder.Acquisition.IndexerSource.Native.IndexerCaps do
  @moduledoc """
  The caps table (#1652): one row per Newznab or Torznab configured indexer, holding its parsed
  `t=caps` answer (`Cinder.Acquisition.Indexer.Newznab.Caps`). It is runtime state of
  `Cinder.Acquisition.IndexerSource.Native`, written only here; `Cinder.Indexers` never writes it,
  and deleting the configured indexer deletes its row (`ON DELETE CASCADE`).

  A row is used for 7 days from its `fetched_at`, as Prowlarr keeps caps, and only while its
  `config_version` equals the configured indexer's (`Cinder.Indexers` raises that counter on a
  base URL, API path, settings, FlareSolverr or secret change), and only while its caps hold a
  `"categories"` list with no bare category id
  (`Cinder.Acquisition.Indexer.Newznab.Caps.current?/1`), where a row stored before #1744 lists
  its ids with no names. `read/2` refetches before answering when the row is 7 days old or more,
  under another version, lists a bare category id, has no `"categories"` list or is missing.
  `read/3`, the search's read, runs that refetch inside the indexer's slot and reads the row
  again there first, under the same rule: a row stored while the read waited for the slot, and
  usable under the configured indexer the read was given, answers with no fetch and no write
  (#1773). A failed fetch answers its error and changes no row: after a failed `read/2` refetch
  the old row stays unusable, so the next read fetches again, and after a failed `refetch/2` a
  row still usable answers the next read. A fetch that succeeds for an indexer deleted meanwhile
  answers its caps and stores no row. A fetch never replaces a row stored under a higher
  `config_version` than the indexer it was handed (#1778): a fetch that started before an edit
  raised the counter, and ends after a fetch under the new version stored its row, answers its
  caps and leaves that row as it was.

  The clock is the `clock` of `config :cinder, Cinder.Acquisition.IndexerSource.Native`, a 0-arity
  function returning a `DateTime`, `DateTime.utc_now/0` by default.
  """
  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  alias Cinder.Acquisition.Indexer.Newznab.Caps
  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Indexers.ConfiguredIndexer
  alias Cinder.Repo

  @type caps :: map()
  @type fetch :: (-> {:ok, caps()} | {:error, term()})
  @type in_slot :: (fetch() -> {:ok, caps()} | {:error, term()})

  @max_age_us 7 * 24 * 60 * 60 * 1_000_000

  @primary_key {:configured_indexer_id, :id, autogenerate: false}
  schema "native_indexer_caps" do
    field :config_version, :integer
    field :caps, :map
    field :fetched_at, :utc_datetime_usec
  end

  @doc """
  The caps of `indexer`: its row's when the row is usable (see the moduledoc), else what `fetch`
  answers. A successful fetch is stored as `refetch/2` says: not for an indexer deleted
  meanwhile, and not over a row under a higher `config_version`.
  """
  @spec read(ConfiguredIndexer.t(), fetch()) :: {:ok, caps()} | {:error, term()}
  def read(%ConfiguredIndexer{} = indexer, fetch) do
    with :none <- stored(indexer), do: refetch(indexer, fetch)
  end

  @doc """
  `read/2` with the refetch run inside `in_slot`, which runs the function it is handed while it
  holds the indexer's slot and answers that function's answer, or an error of its own when it
  never runs it. A usable row answers before `in_slot` is called. Otherwise the function handed
  to `in_slot` reads the row again: when a row stored meanwhile is usable, it answers that row's
  caps and fetches and writes nothing; else it refetches as `read/2` does.
  """
  @spec read(ConfiguredIndexer.t(), fetch(), in_slot()) :: {:ok, caps()} | {:error, term()}
  def read(%ConfiguredIndexer{} = indexer, fetch, in_slot) do
    with :none <- stored(indexer) do
      in_slot.(fn -> read(indexer, fetch) end)
    end
  end

  @doc """
  Fetches the caps of `indexer` with `fetch` whatever its row holds, and stores them on success
  under the indexer's `config_version` while the indexer still exists, unless its row holds a
  higher `config_version`: that row stays as it was, and the fetched caps still answer. A failed
  fetch answers its error and changes no row.
  """
  @spec refetch(ConfiguredIndexer.t(), fetch()) :: {:ok, caps()} | {:error, term()}
  def refetch(%ConfiguredIndexer{} = indexer, fetch) do
    with {:ok, caps} <- fetch.() do
      store(indexer, caps)
      {:ok, caps}
    end
  end

  # The caps of `indexer`'s row while it is usable, else `:none`.
  defp stored(%ConfiguredIndexer{id: id} = indexer) do
    case Repo.get(__MODULE__, id) do
      %__MODULE__{} = row -> if usable?(row, indexer), do: {:ok, row.caps}, else: :none
      nil -> :none
    end
  end

  defp usable?(row, indexer) do
    row.config_version == indexer.config_version and
      DateTime.diff(now(), row.fetched_at, :microsecond) < @max_age_us and
      Caps.current?(row.caps)
  end

  # One upsert whose update runs only on a row under the same or a lower `config_version`: the
  # version check and the write are one SQL statement, so no other write lands between them. On
  # a row under a higher version SQLite skips the update, and
  # `allow_stale: true` makes that skip an answer instead of an `Ecto.StaleEntryError`.
  #
  # A configured indexer deleted while its caps were fetched has no row to point at: the insert
  # fails on the foreign key, and the caps fetched still answer this read. ecto_sqlite3 reports
  # that failure with no constraint name, which no `Ecto.Changeset.foreign_key_constraint/3`
  # matches, so it raises and is rescued here.
  defp store(%ConfiguredIndexer{config_version: version} = indexer, caps) do
    fetched_at = now()

    %__MODULE__{configured_indexer_id: indexer.id}
    |> change(config_version: version, caps: caps, fetched_at: fetched_at)
    |> Repo.insert(
      on_conflict:
        from(row in __MODULE__,
          where: row.config_version <= ^version,
          update: [set: [config_version: ^version, caps: ^caps, fetched_at: ^fetched_at]]
        ),
      conflict_target: :configured_indexer_id,
      allow_stale: true
    )
  rescue
    error in Ecto.ConstraintError ->
      if error.type == :foreign_key, do: :indexer_gone, else: reraise(error, __STACKTRACE__)
  end

  # `fetched_at` stores microseconds, which a clock answering whole seconds lacks.
  defp now do
    clock = :cinder |> Application.get_env(Native, []) |> Keyword.get(:clock, &DateTime.utc_now/0)
    %DateTime{microsecond: {microseconds, _precision}} = now = clock.()
    %{now | microsecond: {microseconds, 6}}
  end
end
