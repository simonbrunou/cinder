defmodule Cinder.Subtitles.SharedFileTest do
  # #2236: a video file that holds several episodes is fetched once for all of them, and an ID match
  # is saved for it only when its cues cover the file. Each test runs the sweep or the import over a
  # real TV library in a temp directory. The videos have no moviehash unless a test gives them one.
  # #2312 also checks single-episode ID matches against opening title cards.
  use Cinder.DataCase, async: false

  import Cinder.CatalogFixtures
  import ExUnit.CaptureLog
  import Mox

  alias Cinder.ConfigCase
  alias Cinder.Library.Filesystem.Disk
  alias Cinder.Library.PostImport
  alias Cinder.LibraryStubs
  alias Cinder.Subtitles
  alias Cinder.Subtitles.{CoverageRejection, Manifest, Sweeper}

  @moduletag :tmp_dir
  @length_s 5_000

  setup :set_mox_global
  setup :verify_on_exit!

  setup %{tmp_dir: tmp} do
    on_exit(fn ->
      :persistent_term.erase({Sweeper, :last_run})
      :persistent_term.erase({Sweeper, :next_run})
    end)

    LibraryStubs.await_subtitle_tasks()
    ConfigCase.put_config(Subtitles.Provider.OpenSubtitles, languages: "fr")

    ConfigCase.put_env(
      media_info: Cinder.Library.MediaInfoMock,
      path_policy: Cinder.Library.PathPolicy,
      tv_library_path: Path.join(tmp, "tv")
    )

    stub_with(Cinder.Library.FilesystemMock, Disk)
    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ -> :too_small end)
    stub(Cinder.Library.MediaServerMock, :scan, fn :tv -> :ok end)
    stub(Cinder.Subtitles.TranslatorMock, :configured?, fn -> false end)
    stub_length({:ok, %{audio: [], subtitles: [], duration: @length_s * 1.0}})
    stub_tracks([])

    season = season_fixture(series_fixture(), %{season_number: 1})
    video = Path.join(tmp, "tv/Show/Show - S01E01-E02.mkv")
    {:ok, season: season, video: video, episodes: hold!(season, video, [1, 2])}
  end

  for {entry, listed} <- [sweep: 1, sweep: 2, import: 1] do
    test "an ID match for episode #{listed} alone is refused by the #{entry}, once",
         %{video: video, episodes: episodes} do
      stub_provider(%{unquote(listed) => [result(1)]}, %{1 => half()})

      {effects, log} = fetch(unquote(entry), video, episodes)
      assert effects == [search: 1, search: 2, download: 1]

      assert log =~
               "#{video} (fr) does not cover the file's 2 episodes: no cue starts in part 3, 4 of 4"

      refute log =~ "Line"
      refute File.exists?(target(video))

      assert {[search: 1, search: 2], _log} = fetch(unquote(entry), video, episodes)
      refute File.exists?(target(video))
    end
  end

  for entry <- [:sweep, :import] do
    test "an ID match that covers the file is saved by the #{entry}",
         %{video: video, episodes: episodes} do
      stub_provider(%{1 => [result(1)]}, %{1 => whole()})

      assert {[search: 1, search: 2, download: 1], _log} = fetch(unquote(entry), video, episodes)
      assert saved(video) == {whole(), "opensubtitles_id"}
    end

    # A hash match needs no length, and the search stops at the first one.
    test "a hash match under any episode is saved by the #{entry}, whatever it covers",
         %{video: video, episodes: episodes} do
      stub_length({:error, :timeout})
      stub_provider(%{1 => [result(1)], 2 => [hash_result(2)]}, %{2 => half()})

      assert {[search: 1, search: 2, download: 2], _log} = fetch(unquote(entry), video, episodes)
      assert saved(video) == {half(), "opensubtitles_hash"}

      File.rm!(target(video))
      stub_provider(%{1 => [hash_result(2)]}, %{2 => half()})
      assert {[search: 1, download: 2], _log} = fetch(unquote(entry), video, episodes)
    end
  end

  # The rows decide, not the episodes the import staged.
  test "an import handed one of the file's episodes searches them all", %{
    video: video,
    episodes: [_first, second]
  } do
    stub_provider(%{2 => [result(1)]}, %{1 => half()})
    assert {[search: 1, search: 2, download: 1], _log} = fetch(:import, video, [second])
    refute File.exists?(target(video))
  end

  test "a file one episode holds as a part is shared too", %{video: video, episodes: [_, second]} do
    Repo.update!(Ecto.Changeset.change(second, file_path: nil, part_file_paths: [video]))
    stub_provider(%{1 => [result(1)]}, %{1 => half()})
    assert {[search: 1, search: 2, download: 1], _log} = sweep()
    refute File.exists?(target(video))
  end

  test "an import whose rows no longer hold the file searches the episodes it staged", %{
    video: video,
    episodes: episodes
  } do
    for episode <- episodes, do: Repo.update!(Ecto.Changeset.change(episode, file_path: nil))
    stub_provider(%{2 => [result(1)]}, %{1 => half()})
    assert {[search: 1, search: 2, download: 1], _log} = fetch(:import, video, episodes)
    refute File.exists?(target(video))
  end

  test "a refused match gives way to the file's own short track, and the next sweep reads neither",
       %{video: video} do
    stub_provider(%{1 => [result(1)]}, %{1 => half()})
    stub_tracks([track(2)])

    assert {[search: 1, search: 2, download: 1, extract: 2], _log} = sweep()
    assert saved(video) == {whole(), "embedded"}
    assert {[search: 1, search: 2], _log} = sweep()
  end

  test "after 3 refusals no ID match is downloaded until one expires, 30 days later", %{
    video: video
  } do
    ids = for file_id <- 1..4, do: result(file_id, downloads: 10 - file_id)
    contents = Map.new(1..5, &{&1, half()})
    # The most downloaded one is listed under episode 2, the next under episode 1, and so on.
    stub_provider(%{1 => Enum.drop_every(ids, 2), 2 => Enum.take_every(ids, 2)}, contents)

    assert Enum.map(1..4, fn _ -> downloads() end) == [[1], [2], [3], []]

    age_refusal!(2, 30 * 86_400 - 60)
    assert downloads() == []

    # Its refusal expired, so the file is the best match again, and refusing it starts 30 new days.
    age_refusal!(2, 30 * 86_400)
    assert downloads() == [2]
    assert downloads() == []
    refute File.exists?(target(video))

    stub_provider(%{1 => ids, 2 => [hash_result(5)]}, contents)
    assert downloads() == [5]
    assert saved(video) == {half(), "opensubtitles_hash"}
  end

  # One other file holds only that episode, the other holds two in half the length.
  test "a match refused for one file is saved for another that it covers", %{
    season: season,
    tmp_dir: tmp
  } do
    stub_provider(%{1 => [result(1)], 3 => [result(1)], 4 => [result(1)]}, %{1 => half()})
    assert downloads() == [1]

    single = Path.join(tmp, "tv/Show/Show - S01E03.mkv")
    short = Path.join(tmp, "tv/Show/Show - S01E04-E05.mkv")
    hold!(season, single, [3])
    hold!(season, short, [4, 5])
    stub_length({:ok, %{audio: [], subtitles: [], duration: @length_s / 2}})

    assert downloads() == [1, 1]
    assert saved(single) == {half(), "opensubtitles_id"}
    assert saved(short) == {half(), "opensubtitles_id"}
  end

  test "the sweep takes the video's own track when any of its episodes recorded one", %{
    video: video,
    episodes: [_first, second]
  } do
    Repo.update!(Ecto.Changeset.change(second, imported_embedded_subtitles: ["fre"]))
    stub_provider(%{}, %{})
    stub_tracks([%{track(2) | packet_count: 900}])
    assert {[extract: 2], _log} = sweep()
    assert saved(video) == {whole(), "own_track"}
  end

  test "a refusal holds for one language, and for the video once it moved", %{
    video: video,
    tmp_dir: tmp,
    episodes: episodes
  } do
    zeros = <<0::size(65_536 * 8)>>

    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ ->
      {:ok, {131_072, zeros, zeros}}
    end)

    stub_provider(%{1 => [result(1), result(1, language: "en")]}, %{1 => half()})
    assert downloads() == [1]

    moved = Path.join(tmp, "tv/Show/Moved - S01E01-E02.mkv")
    File.rename!(video, moved)
    for episode <- episodes, do: Repo.update!(Ecto.Changeset.change(episode, file_path: moved))
    assert downloads() == []

    ConfigCase.put_config(Subtitles.Provider.OpenSubtitles, languages: "en")
    assert downloads() == [1]
  end

  for {name, probe} <- [
        no_duration: {:ok, %{audio: [], subtitles: []}},
        nil_duration: {:ok, %{audio: [], subtitles: [], duration: nil}},
        zero_duration: {:ok, %{audio: [], subtitles: [], duration: 0.0}},
        failed_probe: {:error, :timeout}
      ] do
    test "with an unknown length (#{name}) no ID match is downloaded and the fallback runs", %{
      video: video
    } do
      stub_provider(%{1 => [result(1)]}, %{1 => whole()})
      stub_length(unquote(Macro.escape(probe)))
      stub_tracks([track(2)])

      assert {[search: 1, search: 2, extract: 2], log} = sweep()
      assert log =~ "its length is unknown"
      assert saved(video) == {whole(), "embedded"}
      assert Repo.all(CoverageRejection) == []

      # Nothing was stored, so a later sweep that reads the length downloads the match.
      stub_length({:ok, %{audio: [], subtitles: [], duration: @length_s * 1.0}})
      assert downloads() == [1]
    end
  end

  # Without a probe the video lists no tracks either, so the fallback takes the file beside it.
  test "with no probe configured no ID match is downloaded and the fallback runs", %{video: video} do
    ConfigCase.put_env(media_info: nil)
    File.write!(Path.rootname(video) <> ".fr.sdh.srt", whole())
    stub_provider(%{1 => [result(1)]}, %{1 => half()})

    assert {[search: 1, search: 2], _log} = sweep()
    assert File.read!(target(video)) == whole()
  end

  test "a refusal the database does not store still gives way to the fallback", %{video: video} do
    Repo.query!("""
    CREATE TRIGGER refuse_the_write BEFORE INSERT ON subtitle_coverage_rejections
    BEGIN SELECT RAISE(ABORT, 'no room'); END
    """)

    stub_provider(%{1 => [result(1)]}, %{1 => half()})
    stub_tracks([track(2)])

    assert {[search: 1, search: 2, download: 1, extract: 2], log} = sweep()
    assert log =~ "subtitle coverage rejection store failed"
    assert saved(video) == {whole(), "embedded"}
  end

  test "a half-length ID match already saved stays until a hash match", %{video: video} do
    put_managed!(video, "opensubtitles_id")
    stub_provider(%{1 => [result(1)]}, %{1 => whole(), 2 => whole()})
    assert downloads() == []
    assert saved(video) == {half(), "opensubtitles_id"}

    stub_provider(%{1 => [result(1)], 2 => [hash_result(2)]}, %{2 => whole()})
    assert downloads() == [2]
    assert saved(video) == {whole(), "opensubtitles_hash"}
  end

  test "a refusal, new or stored, leaves the sidecar that is there", %{video: video} do
    put_managed!(video, "release_sidecar")
    stub_provider(%{1 => [result(1)]}, %{1 => half("Other")})
    stub_tracks([track(2)])

    assert {[search: 1, search: 2, download: 1], _log} = sweep()
    assert {[search: 1, search: 2], _log} = sweep()
    assert saved(video) == {half(), "release_sidecar"}
  end

  test "the fallback after empty answers runs once, and not when one search failed", %{
    video: video
  } do
    stub_tracks([track(2)])

    stub_provider(%{1 => {:error, :down}, 2 => []}, %{})
    assert {[search: 1, search: 2], _log} = sweep()

    # Without episode 2's answer the ID match of episode 1 is not judged.
    stub_provider(%{1 => [result(1)], 2 => {:error, :down}}, %{1 => whole()})
    assert {[search: 1, search: 2], _log} = sweep()
    refute File.exists?(target(video))

    stub_provider(%{}, %{})
    assert {[search: 1, search: 2, extract: 2], _log} = sweep()
    assert saved(video) == {whole(), "embedded"}
  end

  test "a hash match is saved though the search of another episode failed", %{video: video} do
    stub_provider(%{1 => {:error, :down}, 2 => [hash_result(2)]}, %{2 => whole()})
    assert downloads() == [2]
    assert saved(video) == {whole(), "opensubtitles_hash"}
  end

  test "a spent quota ends the sweep at the search that reports it" do
    stub_provider(%{1 => {:error, :quota_exceeded}, 2 => [hash_result(2)]}, %{2 => whole()})
    assert {[search: 1], _log} = sweep()
  end

  test "an ID match with another episode's title card gives way to a local track and then another ID",
       %{episodes: [first, second], video: video} do
    set_title(first, "Le déluge de feu")
    set_title(second, "La course du soleil", file_path: nil)
    wrong = card("LA COURSE DU SOLEIL")
    correct = card("LE DÉLUGE DE FEU")
    stub_provider(%{1 => [result(1, downloads: 10), result(2)]}, %{1 => wrong, 2 => correct})
    stub_tracks([track(2)])

    assert {[search: 1, download: 1, extract: 2], log} = sweep()
    refute log =~ "LA COURSE DU SOLEIL"
    assert saved(video) == {whole(), "embedded"}
    assert downloads() == [2]
    assert saved(video) == {correct, "opensubtitles_id"}
  end

  test "a title card refusal for one episode allows the same ID for its own episode",
       %{episodes: [first, second], video: video} do
    other = Path.join(Path.dirname(video), "Other.mkv")
    File.write!(other, "video")
    set_title(first, "La course du soleil")
    set_title(second, "Le déluge de feu", file_path: other)
    put_managed!(video, "release_sidecar")
    content = card("LE DÉLUGE DE FEU")
    stub_provider(%{1 => [result(1)], 2 => [result(1)]}, %{1 => content})

    assert downloads() == [1, 1]
    assert saved(video) == {half(), "release_sidecar"}
    assert saved(other) == {content, "opensubtitles_id"}
    assert downloads() == []

    stub_provider(%{1 => [hash_result(1)]}, %{1 => content})
    assert downloads() == [1]
    assert saved(video) == {content, "opensubtitles_hash"}
  end

  test "a card shared by two other episodes does not block the download",
       %{episodes: [first, second], video: video, season: season} do
    set_title(first, "Le déluge de feu")
    set_title(second, "La course du soleil", file_path: nil)
    set_title(episode_fixture(season, %{episode_number: 3}), "La course du soleil")
    content = card("LA COURSE DU SOLEIL")
    stub_provider(%{1 => [result(1)]}, %{1 => content})

    assert downloads() == [1]
    assert saved(video) == {content, "opensubtitles_id"}
  end

  defp set_title(episode, title, attrs \\ []) do
    Repo.update!(
      Ecto.Changeset.change(episode, [localizations: %{"fr" => %{"title" => title}}] ++ attrs)
    )
  end

  defp card(title), do: String.replace(whole(), "00:04:12,000\nLine", "00:04:12,000\n#{title}")

  defp hold!(season, video, numbers) do
    File.mkdir_p!(Path.dirname(video))
    File.write!(video, "video")

    for number <- numbers do
      season
      |> episode_fixture(%{episode_number: number, file_path: video})
      |> Repo.preload([:episode_coordinates, season: :series])
    end
  end

  # What one fetch asked the outside for, in order, and its log.
  defp fetch(:sweep, _video, _episodes), do: sweep()

  defp fetch(:import, video, episodes) do
    observe(fn ->
      PostImport.fetch_episode_subtitles(episodes, video, [])
      LibraryStubs.await_subtitle_tasks()
    end)
  end

  defp sweep do
    pid = start_supervised!({Sweeper, name: :shared_file_sweeper})
    observed = observe(fn -> assert :ok = Sweeper.poll(pid) end)
    stop_supervised!(Sweeper)
    observed
  end

  defp downloads do
    {effects, _log} = sweep()
    for {:download, file_id} <- effects, do: file_id
  end

  defp observe(fetch) do
    log = capture_log(fetch)
    refute log =~ "crashed"
    {drain([]), log}
  end

  defp drain(acc) do
    receive do
      {:effect, effect} -> drain([effect | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # `answers` maps an episode number to its search results or error, `contents` a file to its text.
  defp stub_provider(answers, contents) do
    test = self()

    stub(Cinder.Subtitles.ProviderMock, :search, fn %{season: 1, episode: number} ->
      send(test, {:effect, {:search, number}})

      case Map.get(answers, number, []) do
        {:error, _reason} = error -> error
        results -> {:ok, results}
      end
    end)

    stub(Cinder.Subtitles.ProviderMock, :download, fn file_id ->
      send(test, {:effect, {:download, file_id}})
      {:ok, Map.fetch!(contents, file_id)}
    end)
  end

  defp stub_length(probe), do: stub(Cinder.Library.MediaInfoMock, :probe, fn _video -> probe end)

  defp stub_tracks(tracks) do
    test = self()
    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn _video -> {:ok, tracks} end)

    stub(Cinder.Library.MediaInfoMock, :extract_subtitle, fn _video, index ->
      send(test, {:effect, {:extract, index}})
      {:ok, whole()}
    end)
  end

  # Too short to be the video's own track, so only the fallback takes it.
  defp track(index),
    do: %{index: index, language: "fre", default?: false, forced?: false, packet_count: 150}

  defp hash_result(file_id), do: result(file_id, moviehash_match: true)

  defp result(file_id, overrides \\ []) do
    Map.merge(
      %{
        file_id: file_id,
        language: "fr",
        downloads: 1,
        hearing_impaired: false,
        ai_translated: false,
        moviehash_match: false
      },
      Map.new(overrides)
    )
  end

  defp put_managed!(video, origin) do
    File.write!(target(video), half())
    manifest = LibraryStubs.subtitle_manifest_json(video, %{"fr" => %{"origin" => origin}})
    File.write!(Manifest.path(video), manifest)
  end

  defp saved(video),
    do: {File.read!(target(video)), Manifest.read(video).tracks["fr"].origin}

  defp target(video), do: Subtitles.sidecar_path(video, "fr")

  defp age_refusal!(file_id, seconds) do
    rejected_at = DateTime.add(DateTime.utc_now(:second), -seconds)
    refusal = Repo.get_by!(CoverageRejection, file_id: to_string(file_id))
    Repo.update!(Ecto.Changeset.change(refusal, rejected_at: rejected_at))
  end

  defp whole, do: cues(@length_s - 100, "Line")
  defp half(text \\ "Line"), do: cues(div(@length_s, 2) - 50, text)

  # A cue every 50 s until `last_s`.
  defp cues(last_s, text) do
    for {at, number} <- Enum.with_index(0..last_s//50, 1), into: "" do
      "#{number}\n#{clock(at)},000 --> #{clock(at + 2)},000\n#{text}\n\n"
    end
  end

  defp clock(seconds), do: seconds |> Time.from_seconds_after_midnight() |> Time.to_iso8601()
end
