defmodule Cinder.Download.IntentCompletion do
  @moduledoc """
  How a download intent ends, and the grab records it leaves (#1981).

  An intent that completes with an owner row (its movie, the TV grab that holds its download, its
  target's book grab) goes to `complete/2`, which tries to consume it: its deletion and its grab
  record (`Cinder.Download.GrabRecord`) commit in one transaction or not at all. An anime grab's
  intent is consumed inside `Cinder.Catalog.Grabs.create_grab_from_intent/1`'s transaction
  instead. Every other end, such as a cleanup that found no download (`:absent`) or removed it
  (`:removed`), a book grab of another target, a refused submission or a dropped intent, deletes
  the intent through `finish/2` or `delete/1` and writes no record. `grab_records/2` reads the
  records. Nothing updates or deletes one.
  """
  import Ecto.Query

  require Logger

  alias Cinder.Download
  alias Cinder.Download.{GrabRecord, Intent}
  alias Cinder.Repo

  @doc "Deletes `intent`; an intent another reconcile deleted already is no error."
  @spec delete(Intent.t()) :: :ok
  def delete(%Intent{} = intent) do
    Repo.delete(intent, allow_stale: true)
    :ok
  end

  @doc "Ends `intent` with no owner: deletes it, writes no record, returns `{:ok, outcome}`."
  @spec finish(Intent.t(), atom()) :: {:ok, atom()}
  def finish(%Intent{} = intent, outcome) when is_atom(outcome) do
    delete(intent)
    {:ok, outcome}
  end

  @doc """
  Tries to end `intent`, whose owner row `owner` is committed, with its grab record (`consume/1`),
  and returns `{:ok, owner}`.

  A raise in `consume/1` rolls its transaction back, so the intent stays and no record is
  written. `complete/2` then logs a warning naming the intent id and the error's module, and
  still returns `{:ok, owner}`. Let through, the raise would reach the `rescue` of
  `Download`'s TV reconcile, whose failed-ownership cleanup removes the download of the grab it
  just created. A later reconcile that still finds the owner row adopts it and tries again.
  """
  @spec complete(Intent.t(), struct()) :: {:ok, struct()}
  def complete(%Intent{} = intent, owner) do
    consume(intent)
    {:ok, owner}
  rescue
    error ->
      Logger.warning(
        "download intent #{intent.id} kept, its grab record not written: " <>
          inspect(error.__struct__)
      )

      {:ok, owner}
  end

  @doc """
  Deletes `intent` and, when that delete removed its row, writes its grab record in the same
  transaction: the caller's when it runs inside one, as
  `Cinder.Catalog.Grabs.create_grab_from_intent/1` does, or a new one. Returns `:recorded`, or
  `:already_completed` when the row was gone already, as after another reconcile, and then writes
  no record.

  The record names the intent's indexer source and id as the block rows of #1645 do
  (`Cinder.Download.block_scope/1`): an intent with an indexer id and no source is Prowlarr's,
  and one with no indexer id records neither. It never copies the intent's `release` map.
  """
  @spec consume(Intent.t()) :: :recorded | :already_completed
  def consume(%Intent{id: id} = intent) do
    {:ok, outcome} =
      Repo.transaction(fn ->
        case Repo.delete_all(from i in Intent, where: i.id == ^id) do
          {1, _} ->
            Repo.insert!(record(intent))
            :recorded

          {0, _} ->
            :already_completed
        end
      end)

    outcome
  end

  defp record(%Intent{} = intent) do
    {source, id} = Download.block_scope(intent) || {nil, nil}

    %GrabRecord{
      kind: intent.kind,
      target_id: intent.target_id,
      episode_ids: intent.episode_ids,
      remote_id: intent.remote_id,
      protocol: intent.protocol,
      release_title: intent.release["title"],
      indexer_source: source,
      indexer_id: id
    }
  end

  @doc """
  The grab records of one item, newest first. `kind` is `:movie` with a movie id, `:book_target`
  with a book target id, or `:episode` with an episode id, which returns the records of each
  single-episode or season-pack grab whose `episode_ids` hold it. It writes nothing.
  """
  @spec grab_records(:movie | :episode | :book_target, integer()) :: [GrabRecord.t()]
  def grab_records(:movie, id) when is_integer(id),
    do: newest_first(from r in GrabRecord, where: r.kind == :movie and r.target_id == ^id)

  def grab_records(:book_target, id) when is_integer(id),
    do: newest_first(from r in GrabRecord, where: r.kind == :book_target and r.target_id == ^id)

  # Only an `:episode` or `:season_pack` intent holds episode ids.
  def grab_records(:episode, id) when is_integer(id) do
    newest_first(
      from r in GrabRecord,
        where: fragment("EXISTS (SELECT 1 FROM json_each(?) WHERE value = ?)", r.episode_ids, ^id)
    )
  end

  defp newest_first(query),
    do: query |> order_by([r], desc: r.inserted_at, desc: r.id) |> Repo.all()
end
