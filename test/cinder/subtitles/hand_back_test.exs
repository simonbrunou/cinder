defmodule Cinder.Subtitles.HandBackTest do
  @moduledoc """
  #994: an import before #918 could mark a subtitle the user put next to the video as a release
  sidecar, so a later fetch can overwrite it. `Subtitles.hand_back/2` drops that manifest entry,
  and only that one.

  A real movies library in a temp directory: `FilesystemMock` delegates to `Disk`, so the manifest
  goes through the real rooted helper.
  """
  use Cinder.DataCase, async: false

  import Mox

  alias Cinder.ConfigCase
  alias Cinder.Library.Filesystem.Disk
  alias Cinder.Library.FilesystemMock
  alias Cinder.Subtitles
  alias Cinder.Subtitles.{Manifest, ProviderMock}

  @moduletag :tmp_dir

  # Bytes no provider writes: the user's own subtitle.
  @hand_placed "1\n00:00:01,000 --> 00:00:02,000\nHAND PLACED\n\n"
  @provider "1\n00:00:01,000 --> 00:00:02,000\nPROVIDER\n\n"

  @sync %{
    "status" => "aligned",
    "method" => "manual",
    "moviehash" => nil,
    "source_sha256" => String.duplicate("a", 64),
    "applied_sha256" => String.duplicate("b", 64),
    "offset_ms" => 1000,
    "rate" => 1.0
  }

  setup :verify_on_exit!

  setup %{tmp_dir: tmp} do
    ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "fr")

    ConfigCase.put_env(
      media_info: nil,
      path_policy: Cinder.Library.PathPolicy,
      movies_library_path: Path.join(tmp, "movies"),
      tv_library_path: Path.join(tmp, "tv")
    )

    video = Path.join(tmp, "movies/M/M.mkv")
    put!(video, "video")
    put!(Subtitles.sidecar_path(video, "fr"), @hand_placed)

    stub_with(FilesystemMock, Disk)
    stub(FilesystemMock, :moviehash_data, fn _ -> :too_small end)

    {:ok, video: video}
  end

  # The four sources a fetch commits over a managed sidecar: an ID match, a hash match, the video's
  # own track, and an embedded track in the local fallback after an empty search.
  describe "a fetch over a release sidecar" do
    for {source, label} <- [
          id: "an ID match",
          hash: "a hash match",
          own_track: "the video's own track",
          embedded: "an embedded track"
        ] do
      test "leaves its bytes unchanged after the hand-back, with #{label}", %{video: video} do
        put_tracks!(video, %{"fr" => release_sidecar()})
        criteria = stub_source(unquote(source), video)

        assert :ok = Subtitles.hand_back(video, "fr")
        assert :ok = Subtitles.fetch_missing(criteria, video, :movies)

        # Positive anchor: the fetch ran for `fr`.
        assert_received {:searched, "fr"}
        refute_received {:downloaded, _file_id}
        refute_received {:extracted, _index}
        assert File.read!(Subtitles.sidecar_path(video, "fr")) == @hand_placed
        refute video |> Manifest.read() |> Manifest.managed?("fr")
      end
    end
  end

  # A re-import of a row that records `fr` hands its subtitle task that language. The marking takes
  # only a sidecar the import placed or one the manifest tracks, and the hand-back removed the
  # second: `placed: []` keeps the first out of the way.
  describe "an import's subtitle task over a release sidecar" do
    test "leaves its bytes unchanged after the hand-back", %{video: video} do
      put_tracks!(video, %{"fr" => release_sidecar()})
      stub_source(:id, video)

      assert :ok = Subtitles.hand_back(video, "fr")

      assert :ok =
               Subtitles.fetch_now(fn -> %{imdb_id: "tt1"} end, video, :movies,
                 languages: ["fr"],
                 placed: []
               )

      assert_received {:searched, "fr"}
      refute_received {:downloaded, _file_id}
      assert File.read!(Subtitles.sidecar_path(video, "fr")) == @hand_placed
      refute video |> Manifest.read() |> Manifest.managed?("fr")
    end
  end

  describe "hand_back/2" do
    for origin <- ~w(opensubtitles_hash opensubtitles_id own_track embedded translated) do
      test "refuses a #{origin} entry and writes nothing", %{video: video} do
        origin = unquote(origin)
        manifest = put_tracks!(video, %{"fr" => %{"origin" => origin, "file" => "M.fr.srt"}})
        deny(FilesystemMock, :write_exclusive, 2)

        assert {:error, {:origin, ^origin}} = Subtitles.hand_back(video, "fr")
        assert File.read!(Manifest.path(video)) == manifest
      end
    end

    test "refuses a language the manifest does not track and writes nothing", %{video: video} do
      deny(FilesystemMock, :write_exclusive, 2)

      assert {:error, :unknown_track} = Subtitles.hand_back(video, "fr")
      refute File.exists?(Manifest.path(video))

      manifest = put_tracks!(video, %{"en" => release_sidecar("M.en.srt")})
      assert {:error, :unknown_track} = Subtitles.hand_back(video, "fr")
      # The code must match the file name's case.
      assert {:error, :unknown_track} = Subtitles.hand_back(video, "EN")
      assert File.read!(Manifest.path(video)) == manifest
    end

    # SidecarTransaction's records: a value that does not decode reads as the field's
    # `_invalid?` flag, which the refusal names instead.
    for {field, value, named} <- [
          {"sync", @sync, :sync},
          {"sync", "garbage", :sync_invalid?},
          {"replacement_cleanup_sync", @sync, :replacement_cleanup_sync},
          {"replacement_cleanup_sync", "garbage", :replacement_cleanup_sync_invalid?},
          {"reset_cleanup_sync", @sync, :reset_cleanup_sync},
          {"reset_cleanup_sync", "garbage", :reset_cleanup_sync_invalid?},
          {"backup_tombstone", %{"identity" => [0, 0, 1]}, :backup_tombstone},
          {"backup_tombstone", "garbage", :backup_tombstone_invalid?}
        ] do
      test "refuses a release sidecar whose entry holds #{named} and writes nothing", %{
        video: video
      } do
        track = Map.put(release_sidecar(), unquote(field), unquote(Macro.escape(value)))
        manifest = put_tracks!(video, %{"fr" => track})
        deny(FilesystemMock, :write_exclusive, 2)

        assert {:error, {:transaction_records, [unquote(named)]}} =
                 Subtitles.hand_back(video, "fr")

        assert File.read!(Manifest.path(video)) == manifest
      end
    end
  end

  defp release_sidecar(file \\ "M.fr.srt"), do: %{"origin" => "release_sidecar", "file" => file}

  # Writes the manifest of `video` with `tracks` and returns its bytes.
  defp put_tracks!(video, tracks, moviehash \\ nil) do
    put!(Manifest.path(video), Jason.encode!(%{video_moviehash: moviehash, tracks: tracks}))
    File.read!(Manifest.path(video))
  end

  # One source of `fr` subtitle bytes that would replace the sidecar; returns the fetch's criteria.
  # A provider candidate matched by ID or by hash, or an empty search and a video with a French
  # track: long enough to be its own track, or not and so only the local fallback's. Each search,
  # download and extraction is reported to the test.
  defp stub_source(source, _video) when source in [:id, :hash] do
    stub_search([
      %{
        file_id: 1,
        language: "fr",
        downloads: 1,
        hearing_impaired: false,
        ai_translated: false,
        moviehash_match: source == :hash
      }
    ])

    %{imdb_id: "tt1"}
  end

  defp stub_source(source, video) when source in [:own_track, :embedded] do
    test = self()
    stub_search([])
    ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
    packet_count = if source == :own_track, do: 900, else: 50

    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video ->
      {:ok,
       [%{index: 2, language: "fre", default?: false, forced?: false, packet_count: packet_count}]}
    end)

    stub(Cinder.Library.MediaInfoMock, :extract_subtitle, fn ^video, index ->
      send(test, {:extracted, index})
      {:ok, @provider}
    end)

    %{imdb_id: "tt1", embedded_subtitles: ["fre"]}
  end

  defp stub_search(results) do
    test = self()

    stub(ProviderMock, :search, fn %{languages: [language]} ->
      send(test, {:searched, language})
      {:ok, results}
    end)

    stub(ProviderMock, :download, fn file_id ->
      send(test, {:downloaded, file_id})
      {:ok, @provider}
    end)
  end

  defp put!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end
end
