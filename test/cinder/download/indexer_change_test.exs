defmodule Cinder.Download.IndexerChangeTest do
  @moduledoc """
  A grab reserved through a native indexer that was deleted, whose secrets no longer decrypt, or
  whose credentials changed after the search is dropped as `:indexer_changed` with no fetch, and
  so is a grab whose source is no longer the selected one when its fetch fails (#1656). An
  `:indexer_auth_failed` grab is dropped and counted as a failed grab.

  The `ClientMock.add/2` stub is the fetch stub: a client fetches the link only inside `add/2`
  (`Cinder.Download.Client`), so a grab whose `add/2` never runs made no fetch. Each stub reports
  its call to the test process, and a test of a dropped grab runs `refute_received` on it.
  """
  use Cinder.DataCase, async: false

  import Ecto.Query
  import Mox
  import Cinder.CatalogFixtures
  import Cinder.PollerHelpers, only: [stub_clean_content: 0]

  alias Cinder.Acquisition.{EbookRelease, Release}
  alias Cinder.Books
  alias Cinder.Books.{BookBlockedRelease, BookTarget}
  alias Cinder.Catalog
  alias Cinder.Catalog.{BlockedRelease, Movie}
  alias Cinder.Download
  alias Cinder.Download.{ClientMock, Intent}
  alias Cinder.Indexers
  alias Cinder.Indexers.ConfiguredIndexer
  alias Cinder.Repo

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub_clean_content()
  end

  @link "magnet:?xt=urn:btih:indexer-change"

  # Each condition sets up a native configured indexer and returns the intent's provenance
  # `{indexer_id, credentials_version}`.
  @conditions %{
    "a deleted configured indexer" => :deleted,
    "an older credentials version" => :older,
    "no credentials version" => :missing,
    "secrets that no longer decrypt" => :undecryptable,
    "no indexer id" => :no_id
  }

  describe "the pending pass" do
    for kind <- [:movie, :episode, :season_pack, :book_target],
        {name, condition} <- @conditions do
      @kind kind
      @condition condition

      test "#{kind}: #{name} drops the grab with no add/2, no strike and no block" do
        target = target(@kind)
        provenance = provenance(@condition)
        intent = reserve(target, native_release(target, provenance))
        watch_client()

        assert :ok = Download.reconcile_pending_intents([intent.kind])

        refute_received {:added, _link}
        assert Repo.get(Intent, intent.id) == nil
        assert_dropped(target, "indexer_changed")
      end
    end
  end

  describe "a book target whose indexer changed" do
    test "is held by a grab that finds its matching intent" do
      {:book_target, book} = target = target(:book_target)
      release = native_release(target, provenance(:deleted))
      intent = reserve(target, release)
      watch_client()

      assert {:error, :indexer_changed} = Download.grab_book_target(book, release)

      refute_received {:added, _link}
      assert Repo.get(Intent, intent.id) == nil
      assert_dropped(target, "indexer_changed")
    end
  end

  # --- helpers ---------------------------------------------------------------------------------

  defp target(:movie) do
    movie = movie_fixture(%{imdb_id: "tt1656#{System.unique_integer([:positive])}"})
    {:ok, movie} = seed_movie_state(movie, %{status: :searching, search_attempts: 3})
    {:movie, movie}
  end

  defp target(kind) when kind in [:episode, :season_pack] do
    series = series_fixture(%{tvdb_id: 99, monitor_strategy: :all})
    season = season_fixture(series)
    numbers = if kind == :episode, do: [1], else: [1, 2]
    episodes = Enum.map(numbers, &episode_fixture(season, %{episode_number: &1}))
    {kind, %{series: series, episodes: episodes}}
  end

  defp target(:book_target), do: {:book_target, monitored_book_target()}

  defp provenance(:deleted) do
    row = indexer!()
    :ok = Indexers.delete(nil, row.id, row.lock_version)
    {row.id, row.credentials_version}
  end

  defp provenance(:older) do
    row = indexer!()
    old = row.credentials_version

    {:ok, %{credentials_version: new}} =
      Indexers.update(nil, row.id, row.lock_version, %{base_url: "https://moved.example"})

    assert new > old
    {row.id, old}
  end

  defp provenance(:missing), do: {indexer!().id, nil}

  defp provenance(:undecryptable) do
    row = indexer!()

    {1, _} =
      Repo.update_all(from(c in ConfiguredIndexer, where: c.id == ^row.id),
        set: [secrets_ciphertext: "not a ciphertext"]
      )

    assert Indexers.fetch_with_secrets(row.id) == {:error, :undecryptable_secrets}
    {row.id, row.credentials_version}
  end

  defp provenance(:no_id), do: {nil, indexer!().credentials_version}

  defp indexer!(overrides \\ []) do
    attrs =
      Map.merge(
        %{
          name: "Indexer #{System.unique_integer([:positive])}",
          type: :newznab,
          base_url: "https://indexer.example",
          api_path: "/api"
        },
        Map.new(overrides)
      )

    {:ok, row} = Indexers.create(nil, attrs, %{"api_key" => "nzb-key-0123456789"})
    row
  end

  defp native_release({:book_target, _target}, {id, version}) do
    %EbookRelease{
      title: "Le Guin - The Dispossessed (EPUB)",
      download_url: @link,
      protocol: :torrent,
      formats: [:epub],
      indexer_source: "native",
      indexer_id: id,
      credentials_version: version
    }
  end

  defp native_release({kind, _target}, provenance),
    do: release(title(kind), "native", provenance)

  defp release(title, source, {id, version}, link \\ @link) do
    %Release{
      title: title,
      download_url: link,
      protocol: :torrent,
      indexer_source: source,
      indexer_id: id,
      credentials_version: version
    }
  end

  defp title(:movie), do: "Inception.2010.1080p.WEB-DL-GRP"
  defp title(:episode), do: "Show.S01E01.1080p.WEB-DL-GRP"
  defp title(:season_pack), do: "Show.S01.1080p.WEB-DL-GRP"

  defp reserve({:movie, movie}, release), do: reserve(:movie, movie.id, [], release)

  defp reserve({kind, %{episodes: episodes}}, release) do
    ids = Enum.map(episodes, & &1.id)
    reserve(kind, hd(ids), ids, release)
  end

  defp reserve({:book_target, target}, %EbookRelease{} = release),
    do: reserve(:book_target, target.id, [], Release.from_book(release))

  defp reserve(kind, target_id, episode_ids, release) do
    {:ok, intent} =
      Download.reserve_intent(%{
        kind: kind,
        target_id: target_id,
        episode_ids: episode_ids,
        protocol: :torrent,
        release: release
      })

    intent
  end

  # The client holds no job for the intent, and its `add/2` (where a client fetches) reports its
  # call and accepts.
  defp watch_client(answer \\ {:ok, "remote-1"}) do
    test_pid = self()
    stub(ClientMock, :find_by_operation_key, fn _key -> :not_found end)
    stub(ClientMock, :status, fn _id -> {:ok, %{state: :downloading}} end)

    stub(ClientMock, :add, fn release, _opts ->
      send(test_pid, {:added, release.download_url})
      answer
    end)
  end

  # What a dropped grab leaves, per kind: no strike, no park and no block row.
  defp assert_dropped({:movie, movie}, _code) do
    assert %Movie{status: :searching, search_attempts: 3} = Repo.reload!(movie)
  end

  defp assert_dropped({_kind, %{series: series, episodes: episodes}}, _code) do
    assert blocked(series.id) == []

    for episode <- episodes,
        do: assert(Repo.reload!(episode).search_attempts == episode.search_attempts)
  end

  defp assert_dropped({:book_target, target}, code) do
    assert %BookTarget{status: :held, hold_reason: ^code} = Repo.reload!(target)
    assert book_blocks(target.id) == []
  end

  defp blocked(series_id),
    do: Repo.all(from b in BlockedRelease, where: b.series_id == ^series_id, select: b.reason)

  defp book_blocks(target_id),
    do:
      Repo.all(
        from b in BookBlockedRelease, where: b.book_target_id == ^target_id, select: b.reason
      )

  defp monitored_book_target do
    id = Integer.to_string(System.unique_integer([:positive]))

    {:ok, profile} =
      Catalog.create_profile(%{
        name: "Ebooks #{id}",
        kind: :ebook,
        handling: :standard,
        library_path: "/tmp/cinder-books-#{id}"
      })

    {:ok, work} =
      Books.upsert_work(%{
        title: "The Dispossessed #{id}",
        identifier: %{provider: "openlibrary", kind: "work", foreign_id: id}
      })

    {:ok, %BookTarget{} = target} = Books.monitor_target(work, :ebook, profile)
    target
  end
end
