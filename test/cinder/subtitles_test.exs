defmodule Cinder.SubtitlesTest do
  # Every test runs against a real movies library in a temp directory: `FilesystemMock` delegates
  # to `Disk` (`Mox.stub_with/2`), so a published sidecar goes through the real rooted helper,
  # and a test overrides only the call it is about (the video's moviehash, a failing write).
  use Cinder.DataCase, async: false

  import Cinder.Test.BarrierFilesystem, only: [fail_once: 1]
  import Mox
  import ExUnit.CaptureLog

  alias Cinder.ConfigCase
  alias Cinder.Library.Filesystem.Disk
  alias Cinder.Subtitles
  alias Cinder.Subtitles.Manifest
  alias Cinder.Subtitles.Moviehash
  alias Cinder.Subtitles.Sync.Worker
  alias Cinder.Subtitles.TrackProbe
  alias Cinder.Subtitles.TrackRejection
  alias Cinder.Subtitles.WantedLanguage
  alias Cinder.Test.DiskTask

  @moduletag :tmp_dir
  @zeros <<0::size(65_536 * 8)>>

  setup :verify_on_exit!

  setup %{tmp_dir: tmp} do
    saved_provider = Application.get_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, [])

    keys = [
      :media_info,
      :filesystem,
      :filesystem_barrier,
      :path_policy,
      :movies_library_path,
      :tv_library_path
    ]

    saved = Map.new(keys, &{&1, Application.get_env(:cinder, &1)})

    on_exit(fn ->
      Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, saved_provider)

      Enum.each(saved, fn
        {key, nil} -> Application.delete_env(:cinder, key)
        {key, value} -> Application.put_env(:cinder, key, value)
      end)
    end)

    Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, languages: "fr")
    Application.put_env(:cinder, :media_info, nil)
    Application.put_env(:cinder, :path_policy, Cinder.Library.PathPolicy)
    Application.put_env(:cinder, :movies_library_path, Path.join(tmp, "movies"))
    Application.put_env(:cinder, :tv_library_path, Path.join(tmp, "tv"))

    video = Path.join(tmp, "movies/M/M.mkv")
    put!(video, "video")

    stub_with(Cinder.Library.FilesystemMock, Disk)
    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ -> :too_small end)
    stub(Cinder.Subtitles.TranslatorMock, :configured?, fn -> true end)

    stub(Cinder.Library.FilesystemMock, :read, fn path ->
      send(self(), {:read, path})
      Disk.read(path)
    end)

    {:ok, video: video}
  end

  test "sidecar_path/2 preserves the normal video.lang.srt name" do
    assert Subtitles.sidecar_path("/lib/M/M.mkv", "fr") == "/lib/M/M.fr.srt"
  end

  test "a current hash manifest re-searches when its target sidecar is missing", %{video: video} do
    moviehash = Moviehash.compute(131_072, @zeros, @zeros)

    put_manifest!(video, %{
      video_moviehash: moviehash,
      tracks: %{"fr" => %{origin: "opensubtitles_hash"}}
    })

    expect(Cinder.Library.FilesystemMock, :moviehash_data, fn ^video ->
      {:ok, {131_072, @zeros, @zeros}}
    end)

    expect(Cinder.Subtitles.ProviderMock, :search, fn %{languages: ["fr"]} ->
      {:ok, [result(1, "fr", moviehash_match: true)]}
    end)

    expect(Cinder.Subtitles.ProviderMock, :download, fn 1 ->
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nHASH SRT\n\n"}
    end)

    expect(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

    assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)

    assert File.read!(Subtitles.sidecar_path(video, "fr")) ==
             "1\n00:00:01,000 --> 00:00:02,000\nHASH SRT\n\n"
  end

  test "a successful OpenSubtitles download enqueues synchronization", %{video: video} do
    parent = self()

    start_supervised!(
      {Worker,
       initial_scan: false,
       analyze: fn video ->
         send(parent, {:analyzed, video})
         []
       end}
    )

    expect(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, [result(1, "fr")]} end)

    expect(Cinder.Subtitles.ProviderMock, :download, fn 1 ->
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nFR SRT\n\n"}
    end)

    expect(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

    assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
    assert_receive {:analyzed, ^video}

    assert File.read!(Subtitles.sidecar_path(video, "fr")) ==
             "1\n00:00:01,000 --> 00:00:02,000\nFR SRT\n\n"

    track = Manifest.read(video).tracks["fr"]
    assert track.file == "M.fr.srt"

    assert track.managed_sha256 ==
             "1\n00:00:01,000 --> 00:00:02,000\nFR SRT\n\n"
             |> then(&:crypto.hash(:sha256, &1))
             |> Base.encode16(case: :lower)
  end

  test "an unacknowledged publication is verified before provenance is written", %{
    video: video
  } do
    target = Subtitles.sidecar_path(video, "fr")

    stub(Cinder.Library.FilesystemMock, :rename_exclusive, fn source, destination ->
      with :ok <- Disk.rename_exclusive(source, destination) do
        if destination == target,
          do: {:error, {:effect_committed, "rename_exclusive", %{"reason" => "EIO"}}},
          else: :ok
      end
    end)

    expect(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, [result(1, "fr")]} end)

    expect(Cinder.Subtitles.ProviderMock, :download, fn 1 ->
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nFR SRT\n\n"}
    end)

    expect(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

    log =
      capture_log(fn ->
        assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
      end)

    assert log =~ "subtitle publication unacknowledged for #{target}"
    assert File.read!(target) == "1\n00:00:01,000 --> 00:00:02,000\nFR SRT\n\n"
    assert Manifest.read(video).tracks["fr"].file == "M.fr.srt"
  end

  test "a transient moviehash read failure preserves a verified sibling's provenance", %{
    video: video
  } do
    target_en = Subtitles.sidecar_path(video, "en")
    target_fr = Subtitles.sidecar_path(video, "fr")
    moviehash = Moviehash.compute(131_072, @zeros, @zeros)
    en_bytes = "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n"

    Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, languages: "en,fr")
    put!(target_en, en_bytes)

    put_manifest!(video, %{
      video_moviehash: moviehash,
      tracks: %{"en" => %{origin: "opensubtitles_hash"}}
    })

    expect(Cinder.Library.FilesystemMock, :moviehash_data, fn ^video -> {:error, :eio} end)

    expect(Cinder.Subtitles.ProviderMock, :search, 2, fn
      %{languages: ["en"]} -> {:ok, [result(9, "en")]}
      %{languages: ["fr"]} -> {:ok, [result(1, "fr")]}
    end)

    stub(Cinder.Subtitles.ProviderMock, :download, fn
      1 -> {:ok, "1\n00:00:01,000 --> 00:00:02,000\nBonjour\n\n"}
      9 -> {:ok, "1\n00:00:01,000 --> 00:00:02,000\nDOWNGRADED EN\n\n"}
    end)

    stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

    assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)

    assert File.read!(target_en) == en_bytes
    assert File.read!(target_fr) == "1\n00:00:01,000 --> 00:00:02,000\nBonjour\n\n"

    assert %{
             video_moviehash: ^moviehash,
             tracks: %{
               "en" => %{origin: "opensubtitles_hash"},
               "fr" => %{origin: "opensubtitles_id"}
             }
           } = Manifest.read(video)

    assert Manifest.stable?(Manifest.read(video), moviehash, "en")
  end

  test "an HTML provider body does not clobber an existing good sidecar", %{video: video} do
    target = Subtitles.sidecar_path(video, "fr")
    good_content = "1\n00:00:01,000 --> 00:00:02,000\nGOOD SRT\n\n"
    good_sha256 = digest(good_content)
    put!(target, good_content)

    put_manifest!(video, %{
      video_moviehash: nil,
      tracks: %{
        "fr" => %{origin: "opensubtitles_hash", file: "M.fr.srt", managed_sha256: good_sha256}
      }
    })

    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn ^video ->
      {:ok, {131_072, @zeros, @zeros}}
    end)

    expect(Cinder.Subtitles.ProviderMock, :search, fn _ ->
      {:ok, [result(1, "fr", moviehash_match: true)]}
    end)

    expect(Cinder.Subtitles.ProviderMock, :download, fn 1 ->
      {:ok, "<html><body>Cloudflare interstitial</body></html>"}
    end)

    deny(Cinder.Library.MediaServerMock, :scan, 1)

    log =
      capture_log(fn ->
        assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
      end)

    assert log =~ "failed validation"
    assert File.read!(target) == good_content

    assert %{tracks: %{"fr" => %{origin: "opensubtitles_hash", managed_sha256: ^good_sha256}}} =
             Manifest.read(video)
  end

  test "a manifest failure restores the previous managed sidecar", %{video: video} do
    target = Subtitles.sidecar_path(video, "fr")
    put!(target, "1\n00:00:01,000 --> 00:00:02,000\nOLD SRT\n\n")

    put_manifest!(video, %{
      video_moviehash: nil,
      tracks: %{"fr" => %{origin: "opensubtitles_id"}}
    })

    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn ^video ->
      {:ok, {131_072, @zeros, @zeros}}
    end)

    fail_manifest_writes()

    expect(Cinder.Subtitles.ProviderMock, :search, fn _ ->
      {:ok, [result(1, "fr", moviehash_match: true)]}
    end)

    expect(Cinder.Subtitles.ProviderMock, :download, fn 1 ->
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nNEW SRT\n\n"}
    end)

    deny(Cinder.Library.MediaServerMock, :scan, 1)

    log =
      capture_log(fn ->
        assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
      end)

    assert log =~ "subtitle provenance write failed for #{video} (fr): {:error, :eio}"
    assert File.read!(target) == "1\n00:00:01,000 --> 00:00:02,000\nOLD SRT\n\n"
    assert %{tracks: %{"fr" => %{origin: "opensubtitles_id"}}} = Manifest.read(video)
  end

  # #1202: the download arrives, but the manifest it must be recorded in cannot be read.
  test "a manifest that cannot be read keeps the previous managed sidecar and every record", %{
    video: video
  } do
    target = Subtitles.sidecar_path(video, "fr")
    put!(target, "1\n00:00:01,000 --> 00:00:02,000\nOLD SRT\n\n")

    put_manifest!(video, %{
      video_moviehash: nil,
      tracks: %{"en" => %{origin: "embedded"}, "fr" => %{origin: "opensubtitles_id"}}
    })

    manifest_path = Manifest.path(video)
    manifest = File.read!(manifest_path)

    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn ^video ->
      {:ok, {131_072, @zeros, @zeros}}
    end)

    stub(Cinder.Library.FilesystemMock, :read, fn
      ^manifest_path ->
        if Process.get(:manifest_unreadable), do: {:error, :eio}, else: Disk.read(manifest_path)

      path ->
        Disk.read(path)
    end)

    expect(Cinder.Subtitles.ProviderMock, :search, fn _ ->
      {:ok, [result(1, "fr", moviehash_match: true)]}
    end)

    expect(Cinder.Subtitles.ProviderMock, :download, fn 1 ->
      Process.put(:manifest_unreadable, true)
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nNEW SRT\n\n"}
    end)

    deny(Cinder.Library.MediaServerMock, :scan, 1)

    log =
      capture_log(fn ->
        assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
      end)

    assert log =~ "subtitle manifest cannot be read for #{video}: :eio"

    assert log =~
             "subtitle provenance write failed for #{video} (fr): " <>
               "{:error, {:unreadable_manifest, :eio}}"

    assert File.read!(target) == "1\n00:00:01,000 --> 00:00:02,000\nOLD SRT\n\n"
    assert File.read!(manifest_path) == manifest
  end

  describe "the video's own track" do
    setup do
      Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)

      stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ ->
        {:ok, {131_072, @zeros, @zeros}}
      end)

      :ok
    end

    # A full French dialogue track comes with the video: it replaces a download, the one not for
    # the hearing impaired wins over the longer SDH one, a forced signs track never qualifies, and
    # once written it is stable for this file, so the next sweep neither probes nor searches.
    test "is preferred over a download and then left alone", %{video: video} do
      expect(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video ->
        {:ok,
         [
           %{index: 2, language: "fre", default?: true, forced?: true, packet_count: 40},
           %{
             index: 3,
             language: "fre",
             default?: false,
             forced?: false,
             hearing_impaired?: true,
             packet_count: 900
           },
           %{
             index: 4,
             language: "fre",
             default?: false,
             forced?: false,
             hearing_impaired?: false,
             packet_count: 850
           }
         ]}
      end)

      expect(Cinder.Library.MediaInfoMock, :extract_subtitle, fn ^video, 4 ->
        {:ok, "1\n00:00:01,000 --> 00:00:02,000\nOWN TRACK\n\n"}
      end)

      expect(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

      criteria = %{imdb_id: "tt1", embedded_subtitles: ["eng", "fre"]}
      assert :ok = Subtitles.fetch_missing(criteria, video, :movies)

      assert File.read!(Subtitles.sidecar_path(video, "fr")) ==
               "1\n00:00:01,000 --> 00:00:02,000\nOWN TRACK\n\n"

      assert %{tracks: %{"fr" => %{origin: "own_track"}}} = Manifest.read(video)
      assert :ok = Subtitles.fetch_missing(criteria, video, :movies)
    end

    test "is not looked for once a sweep has spent its own-track time", %{video: video} do
      expect(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:error, :down} end)
      spent = System.monotonic_time(:millisecond) - 1

      capture_log(fn ->
        assert :ok =
                 Subtitles.fetch_missing(
                   %{imdb_id: "tt1", embedded_subtitles: ["fre"], own_track_until: spent},
                   video,
                   :movies
                 )
      end)
    end

    test "never replaces a sidecar the operator retimed by hand", %{video: video} do
      target = Subtitles.sidecar_path(video, "fr")
      content = "1\n00:00:01,000 --> 00:00:02,000\nRETIMED\n\n"
      put!(target, content)

      put_manifest!(video, %{
        video_moviehash: nil,
        tracks: %{
          "fr" => %{
            origin: "opensubtitles_id",
            sync: %{
              version: 6,
              status: "aligned",
              method: "manual",
              moviehash: nil,
              source_sha256: String.duplicate("a", 64),
              applied_sha256: String.duplicate("b", 64),
              offset_ms: 500,
              rate: 1.0
            }
          }
        }
      })

      expect(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:error, :down} end)

      capture_log(fn ->
        assert :ok =
                 Subtitles.fetch_missing(
                   %{imdb_id: "tt1", embedded_subtitles: ["fre"]},
                   video,
                   :movies
                 )
      end)

      assert File.read!(target) == content
    end
  end

  # #861: listing a video's tracks and extracting one each read the whole file. A sweep over a file
  # that did not change must not read it again for a result that cannot change. The stubs count
  # every read and every commit (a commit asks the media server to scan): an unstubbed mock would
  # raise inside fetch_one/6's rescue, and a negative test could not tell that from no read.
  describe "a sweep over a file it already read" do
    # An ASS typesetting track converted to SRT: a blank line inside a cue fails both the timing
    # check, which the own-track path and the embedded fallback run, and the SRT parser, which
    # a translation source must pass (Monogatari on prod).
    @broken "1\n00:00:01,000 --> 00:00:02,000\nLine one\n\nLine after blank\n\n" <>
              "2\n00:00:03,000 --> 00:00:04,000\nTwo\n\n"
    @srt "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n"
    @other "1\n00:00:01,000 --> 00:00:02,000\n[Door creaks]\n\n"
    # A cue that ends before it starts: the SRT parser accepts it, the timing check does not.
    @reversed "1\n00:00:02,000 --> 00:00:01,000\nHello\n\n"

    setup do
      ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
      put_moviehash!(131_072)
      test = self()

      stub(Cinder.Library.MediaServerMock, :scan, fn kind ->
        send(test, {:scan, kind})
        :ok
      end)

      :ok
    end

    # Entries written between #1068 and #1071 record no track. The probe row is stored, as it is
    # for every file an embedded sidecar came out of.
    for {label, recorded} <- [
          {"no track", %{}},
          {"a track that is no candidate", %{source_track: 9}}
        ] do
      test "extracts once an embedded sidecar from this file that records #{label}", %{
        video: video
      } do
        moviehash = Moviehash.compute(131_072, @zeros, @zeros)
        target = Subtitles.sidecar_path(video, "fr")

        entry =
          Map.merge(
            %{origin: "embedded", source_moviehash: moviehash},
            unquote(Macro.escape(recorded))
          )

        put!(target, @other)
        put_manifest!(video, %{video_moviehash: moviehash, tracks: %{"fr" => entry}})
        assert {:ok, _tracks} = TrackProbe.tracks(moviehash, fn -> {:ok, [track(2, "fre")]} end)
        stub_reads(video, {:ok, [track(2, "fre")]}, %{2 => {:ok, @srt}})
        stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)

        assert effects(%{imdb_id: "tt1"}, video) == [{:extract, 2}, {:scan, :movies}]
        assert File.read!(target) == @srt
        assert %{tracks: %{"fr" => %{origin: "embedded", source_track: 2}}} = Manifest.read(video)
        assert effects(%{imdb_id: "tt1"}, video) == []
      end
    end

    test "does not extract a default track that did not parse as a translation source", %{
      video: video
    } do
      stub_reads(video, {:ok, [track(3, "eng", default?: true)]}, %{3 => {:ok, @broken}})
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)

      assert effects(%{imdb_id: "tt1"}, video) == [:probe, {:extract, 3}]
      assert effects(%{imdb_id: "tt1"}, video) == []
    end

    # A forced sidecar holds only the lines the audio does not carry, as a forced track does.
    for name <- ~w(M.fr.forced.srt M.en.forced.srt) do
      test "never takes #{name} as a source for a missing target", %{video: video} do
        sidecar = Path.join(Path.dirname(video), unquote(name))
        put!(sidecar, @srt)
        stub_default_track(video, :none)
        stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
        stub_translate()

        assert effects(%{imdb_id: "tt1"}, video) == [:probe]
        refute_received {:read, ^sidecar}
        refute_received {:translate, _language}
        refute File.exists?(Subtitles.sidecar_path(video, "fr"))
      end
    end

    # ffprobe's stderr merged into its JSON once broke the probe of a whole file on every sweep.
    test "does not probe again a file whose probe output did not parse", %{video: video} do
      stub_reads(video, {:error, %Jason.DecodeError{position: 0, data: ""}}, %{})
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:error, :down} end)
      criteria = %{imdb_id: "tt1", embedded_subtitles: ["fre"]}

      assert effects(criteria, video) == [:probe]
      assert effects(criteria, video) == []
    end

    # A busy disk times out a probe and fails an extraction the same way a damaged file would.
    test "probes and extracts again after a timeout", %{video: video} do
      stub_reads(video, {:error, :timeout}, %{})
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:error, :down} end)
      criteria = %{imdb_id: "tt1", embedded_subtitles: ["fre"]}

      assert effects(criteria, video) == [:probe]
      assert effects(criteria, video) == [:probe]

      put_moviehash!(131_073)
      stub_reads(video, {:ok, [own_track(3, "fre")]}, %{3 => {:error, :timeout}})

      assert effects(criteria, video) == [:probe, {:extract, 3}]
      assert effects(criteria, video) == [{:extract, 3}]
    end

    # The content parses as SRT, so only the guard keeps it from being translated into its own
    # language.
    test "never translates a default candidate the timing check rejects into its language", %{
      video: video
    } do
      reversed = "1\n00:00:02,000 --> 00:00:01,000\nHello\n\n"
      stub_reads(video, {:ok, [track(2, "fre", default?: true)]}, %{2 => {:ok, reversed}})
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub_translate()

      assert effects(%{imdb_id: "tt1"}, video) == [:probe, {:extract, 2}]
      refute_received {:translate, _language}
      refute File.exists?(Subtitles.sidecar_path(video, "fr"))
      assert effects(%{imdb_id: "tt1"}, video) == []
      refute_received {:translate, _language}
    end

    # Without a moviehash nothing is stored, so each sweep extracts the track again. Both
    # languages would translate the same track: one fetch checks and logs it once.
    test "checks a rejected default track once per fetch without a moviehash", %{video: video} do
      ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "fr,de")
      stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ -> :too_small end)
      stub_reads(video, {:ok, [track(3, "eng", default?: true)]}, %{3 => {:ok, @reversed}})
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub_translate()

      for _sweep <- 1..2 do
        log =
          info_log(fn ->
            assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
          end)

        refute log =~ "crashed"
        assert length(Regex.scan(~r/track 3 of .* failed the timing check/, log)) == 1
        assert drain_effects([]) == [:probe, {:extract, 3}]
        refute_received {:translate, _language}
      end

      refute File.exists?(Subtitles.sidecar_path(video, "fr"))
      refute File.exists?(Subtitles.sidecar_path(video, "de"))
      assert Repo.aggregate(TrackRejection, :count) == 0
    end

    # A valid source can still render to content the check rejects. That comes from the
    # translator, so nothing is stored for the track.
    test "writes no translation that fails the timing check", %{video: video} do
      stub_reads(video, {:ok, [track(3, "eng", default?: true)]}, %{3 => {:ok, @srt}})
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      test = self()

      stub(Cinder.Subtitles.TranslatorMock, :translate, fn ["Hello"], "fr" ->
        send(test, {:translate, "fr"})
        {:ok, [""]}
      end)

      log =
        capture_log(fn ->
          assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
        end)

      assert log =~ "subtitle translation for #{video} (fr) failed the timing check"
      assert_received {:translate, "fr"}
      assert drain_effects([]) == [:probe, {:extract, 3}]
      refute File.exists?(Subtitles.sidecar_path(video, "fr"))
      assert Repo.aggregate(TrackRejection, :count) == 0
    end

    # Before #1109 the read failure of the sidecar listed first ended the copy there.
    test "copies M.fr.sdh.srt when M.fre.srt cannot be read", %{video: video} do
      unflagged = Path.join(Path.dirname(video), "M.fre.srt")
      put!(unflagged, @srt)
      put!(Path.join(Path.dirname(video), "M.fr.sdh.srt"), @other)
      list_first(unflagged)
      stub_default_track(video, :none)
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub_translate()

      stub(Cinder.Library.FilesystemMock, :read, fn
        ^unflagged -> {:error, :eacces}
        path -> Disk.read(path)
      end)

      assert effects(%{imdb_id: "tt1"}, video) == [:probe, {:scan, :movies}]
      refute_received {:translate, _language}
      assert File.read!(Subtitles.sidecar_path(video, "fr")) == @other
    end

    # The source for German is picked apart from the copy for French: the failing M.fre.srt is
    # passed over for M.eng.srt, which French then takes too, read once for both.
    test "translates M.eng.srt into both wanted languages when M.fre.srt listed first fails", %{
      video: video
    } do
      ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "de,fr")
      fre = Path.join(Path.dirname(video), "M.fre.srt")
      source = Path.join(Path.dirname(video), "M.eng.srt")
      put!(fre, @reversed)
      put!(source, @srt)
      list_first(fre)
      stub_default_track(video, :none)
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub_translate()

      assert effects(%{imdb_id: "tt1"}, video) == [:probe, {:scan, :movies}, {:scan, :movies}]
      assert_received {:read, ^source}
      refute_received {:read, ^source}
      assert_received {:translate, "de"}
      assert_received {:translate, "fr"}
      assert File.read!(Subtitles.sidecar_path(video, "de")) == @srt
      assert File.read!(Subtitles.sidecar_path(video, "fr")) == @srt
    end

    # The source picked for French is in German, so German never takes it: before #1270 the fetch
    # kept one source for every wanted language and translated German into German.
    test "never translates M.deu.srt into German after translating it into French", %{
      video: video
    } do
      ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "fr,de")
      deu = Path.join(Path.dirname(video), "M.deu.srt")
      put!(deu, @srt)
      stub_reads_of(deu, [:disk, {:error, :eio}])
      stub_default_track(video, :none)
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub_translate()

      assert effects(%{imdb_id: "tt1"}, video) == [:probe, {:scan, :movies}]
      assert_received {:translate, "fr"}
      refute_received {:translate, _language}
      assert File.read!(Subtitles.sidecar_path(video, "fr")) == @srt
      refute File.exists?(Subtitles.sidecar_path(video, "de"))
    end

    # `M.eo.srt` reads as `und`, since Esperanto is no language `WantedLanguage.name_language/1`
    # knows, so only the target's own exclusion keeps it out. It is listed here because it appeared
    # after the fetch found the target missing.
    test "never translates the target that appeared after it was found missing", %{video: video} do
      ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "eo")
      target = Subtitles.sidecar_path(video, "eo")
      assert WantedLanguage.name_language(target) == "und"
      appear_on_listing(target, @srt)
      stub_default_track(video, :none)
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub_translate()

      assert effects(%{imdb_id: "tt1"}, video) == [:probe]
      refute_received {:read, ^target}
      refute_received {:translate, _language}
      assert File.read!(target) == @srt
    end
  end

  # #1110: before #1072 the embedded fallback wrote a track without the timing check. A sweep
  # tries only the candidates ranked ahead of the track an entry records (#1071), so such a sidecar
  # stayed until an OpenSubtitles match replaced it (Monogatari and Frieren on prod). The fetch now
  # checks a held embedded sidecar's own bytes, removes one that fails and carries on as for a
  # missing target.
  describe "a held embedded sidecar that fails the timing check" do
    setup %{video: video} do
      ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
      put_moviehash!(131_072)
      test = self()

      stub(Cinder.Library.MediaServerMock, :scan, fn kind ->
        send(test, {:scan, kind})
        :ok
      end)

      {:ok, target: target(video)}
    end

    # Bytes other than the ones Cinder wrote are someone's edit.
    test "is kept when its bytes are not the ones Cinder wrote", %{video: video, target: target} do
      put_embedded!(video, @other, source_moviehash: moviehash(), source_track: 2)
      File.write!(target, @broken)
      entry = Manifest.read(video).tracks["fr"]
      stub_reads(video, {:ok, [track(2, "fre")]}, %{2 => {:ok, @broken}})
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)

      assert effects(%{imdb_id: "tt1"}, video) == [:probe]
      assert File.read!(target) == @broken
      assert Manifest.read(video).tracks["fr"] == entry
    end

    test "is replaced in the same fetch by a translation of the default track", %{
      video: video,
      target: target
    } do
      put_embedded!(video, @broken, source_moviehash: moviehash(), source_track: 2)

      stub_reads(video, {:ok, [track(2, "fre"), track(3, "eng", default?: true)]}, %{
        2 => {:ok, @broken},
        3 => {:ok, @srt}
      })

      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub_translate()

      assert effects(%{imdb_id: "tt1"}, video) ==
               [{:scan, :movies}, :probe, {:extract, 2}, {:extract, 3}, {:scan, :movies}]

      assert_received {:translate, "fr"}
      assert File.read!(target) =~ "Hello"
      assert %{tracks: %{"fr" => %{origin: "translated"}}} = Manifest.read(video)
    end

    test "logs one line naming its path, its language and the reason", %{
      video: video,
      target: target
    } do
      put_embedded!(video, @broken, source_moviehash: moviehash(), source_track: 2)
      TrackRejection.reject(moviehash(), 2, :timing)
      stub_reads(video, {:ok, [track(2, "fre")]}, %{})
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)

      log =
        info_log(fn ->
          assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
        end)

      assert [line] = Regex.scan(~r/^.*failed the timing check.*$/m, log)
      assert line |> hd() |> String.contains?([target])
      assert line |> hd() =~ "(fr)"
      assert line |> hd() =~ "invalid_subtitle"
      refute log =~ "subtitle sidecar #{target}"

      log =
        info_log(fn ->
          assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
        end)

      refute log =~ "failed the timing check"
    end

    # The sidecar changed between the check's read and the removal: nothing is removed, and the
    # fetch goes on as for a sidecar it holds.
    test "is kept when its bytes change before the removal", %{video: video, target: target} do
      put_embedded!(video, @broken, source_moviehash: moviehash(), source_track: 2)
      entry = Manifest.read(video).tracks["fr"]
      TrackRejection.reject(moviehash(), 2, :timing)
      stub_reads(video, {:ok, [track(2, "fre")]}, %{})
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)

      stub(Cinder.Library.FilesystemMock, :read, fn path ->
        result = Disk.read(path)
        if path == target, do: File.write!(target, @srt)
        result
      end)

      assert removal_log(video) =~ "subtitle removal failed for #{target}"
      assert drain_effects([]) == [:probe]
      assert File.read!(target) == @srt
      assert Manifest.read(video).tracks["fr"] == entry
    end
  end

  # #573: Mandarin's own `cmn` is no Cantonese track, exact or tolerated, so it is never extracted
  # for `cn`; a `yue` track in the same place is.
  for {code, extracted?} <- [{"cmn", false}, {"yue", true}] do
    test "a wanted cn (Cantonese) #{if extracted?, do: "extracts", else: "never extracts"} a lone #{code} track",
         %{video: video} do
      Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, languages: "cn")
      Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)
      test_pid = self()
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

      stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video ->
        {:ok, [%{index: 2, language: unquote(code), default?: false, forced?: false}]}
      end)

      stub(Cinder.Library.MediaInfoMock, :extract_subtitle, fn ^video, 2 ->
        send(test_pid, :extracted)
        {:ok, "1\n00:00:01,000 --> 00:00:02,000\nCantonese SRT\n\n"}
      end)

      log =
        capture_log(fn ->
          assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
        end)

      refute log =~ "crashed"

      if unquote(extracted?) do
        assert_received :extracted
        assert %{tracks: %{"cn" => %{origin: "embedded"}}} = Manifest.read(video)
      else
        refute_received :extracted
        refute File.exists?(Subtitles.sidecar_path(video, "cn"))
      end
    end
  end

  # #1434: a track the base language of a wanted code with a subtag takes is a tolerated match, so
  # the local fallback extracts it once the search finds nothing, as it extracts a `por` track for
  # a wanted `pt`.
  for {wanted, code} <- [{"pt", "por"}, {"pt-br", "por"}, {"zh-hant", "chi"}] do
    test "a wanted #{wanted} extracts a lone non-forced #{code} track when the search finds nothing",
         %{video: video} do
      ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: unquote(wanted))
      ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
      test_pid = self()
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

      stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video ->
        {:ok, [%{index: 2, language: unquote(code), default?: false, forced?: false}]}
      end)

      stub(Cinder.Library.MediaInfoMock, :extract_subtitle, fn ^video, 2 ->
        send(test_pid, :extracted)
        {:ok, "1\n00:00:01,000 --> 00:00:02,000\nTrack SRT\n\n"}
      end)

      log =
        capture_log(fn ->
          assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
        end)

      refute log =~ "crashed"
      assert_received :extracted

      assert File.read!(Subtitles.sidecar_path(video, unquote(wanted))) ==
               "1\n00:00:01,000 --> 00:00:02,000\nTrack SRT\n\n"

      assert %{tracks: %{unquote(wanted) => %{origin: "embedded"}}} = Manifest.read(video)
    end
  end

  # #1434: the effect the maintainer accepted. A managed translation or ID-matched download, neither
  # a stable entry, gives way to a newly matching `por` track once the search finds nothing.
  for origin <- ~w(translated opensubtitles_id) do
    test "a wanted pt-br replaces its managed #{origin} sidecar with a por track when the search finds nothing",
         %{video: video} do
      replaces_with_por_track(video, unquote(origin))
    end
  end

  defp replaces_with_por_track(video, origin) do
    ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "pt-br")
    ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
    target = Subtitles.sidecar_path(video, "pt-br")
    put!(target, "1\n00:00:01,000 --> 00:00:02,000\nOlder SRT\n\n")
    put_manifest!(video, %{video_moviehash: nil, tracks: %{"pt-br" => %{origin: origin}}})

    expect(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)

    expect(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video ->
      {:ok, [%{index: 2, language: "por", default?: false, forced?: false}]}
    end)

    expect(Cinder.Library.MediaInfoMock, :extract_subtitle, fn ^video, 2 ->
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nTrack SRT\n\n"}
    end)

    expect(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

    assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
    assert File.read!(target) == "1\n00:00:01,000 --> 00:00:02,000\nTrack SRT\n\n"
    assert %{tracks: %{"pt-br" => %{origin: "embedded"}}} = Manifest.read(video)
  end

  test "an unmarked target sidecar is never overwritten even when a provider candidate exists", %{
    video: video
  } do
    target = Subtitles.sidecar_path(video, "fr")
    put!(target, "manual")

    expect(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, [result(1, "fr")]} end)

    deny(Cinder.Library.FilesystemMock, :exchange, 2)
    deny(Cinder.Library.FilesystemMock, :rename_exclusive, 2)

    assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
    assert File.read!(target) == "manual"
  end

  test "a default embedded track never replaces an existing release-sidecar target", %{
    video: video
  } do
    Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)
    target = Subtitles.sidecar_path(video, "fr")
    put!(target, "1\n00:00:01,000 --> 00:00:02,000\nBonjour original\n\n")

    put_manifest!(video, %{
      video_moviehash: nil,
      tracks: %{"fr" => %{origin: "release_sidecar"}}
    })

    expect(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)

    expect(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video ->
      {:ok, [%{index: 3, language: "en", default?: true, forced?: false}]}
    end)

    # A translation could not replace the target, so the default track is not even extracted: that
    # would read the whole file for nothing (#861).
    stub(Cinder.Library.MediaInfoMock, :extract_subtitle, fn ^video, index ->
      send(self(), {:extract, index})
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nHello\n\n"}
    end)

    stub(Cinder.Subtitles.TranslatorMock, :translate, fn ["Hello"], "fr" ->
      {:ok, ["MACHINE-EN->FR: Hello"]}
    end)

    stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

    log =
      capture_log(fn ->
        assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
      end)

    refute_received {:extract, _index}
    refute log =~ "crashed"
    assert File.read!(target) == "1\n00:00:01,000 --> 00:00:02,000\nBonjour original\n\n"
    assert %{tracks: %{"fr" => %{origin: "release_sidecar"}}} = Manifest.read(video)
  end

  # #1202: on an unreadable manifest the marking cannot see the verified track it must keep, so it
  # skips the language, even though the next read succeeds.
  describe "release-sidecar marking whose manifest read fails" do
    test "from an import keeps a verified track and returns the fetch's answer", %{
      video: video
    } do
      put!(video, String.duplicate("v", 131_072))
      fail_once(%{operation: :read, source_contains: ".cinder-subtitles.json", reason: :eio})
      # The failure swapped `FilesystemMock` for `BarrierFilesystem`, which hashes the real file.
      assert {:ok, moviehash} = Moviehash.of_file(video)
      manifest = put_verified_track!(video, moviehash)
      target = Subtitles.sidecar_path(video, "fr")
      # The stable French track needs no fetch; the English one makes the fetch's answer visible.
      Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, languages: "fr,en")

      expect(Cinder.Subtitles.ProviderMock, :search, fn %{languages: ["en"]} ->
        {:error, :quota_exceeded}
      end)

      log =
        capture_log(fn ->
          assert :quota_exceeded =
                   Subtitles.fetch_now(fn -> %{imdb_id: "tt1"} end, video, :movies,
                     languages: ["fr"],
                     placed: [target]
                   )
        end)

      assert File.read!(Manifest.path(video)) == manifest
      assert log =~ "subtitle release sidecar left unmarked for #{target}"
      refute log =~ "crashed"
    end
  end

  test "sidecar_source never reclassifies the canonical target as its own translation source",
       %{video: video} do
    Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)
    target = Subtitles.sidecar_path(video, "fr")
    put!(target, "1\n00:00:01,000 --> 00:00:02,000\nProvider FR\n\n")

    put_manifest!(video, %{
      video_moviehash: nil,
      tracks: %{"fr" => %{origin: "opensubtitles_id"}}
    })

    expect(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
    expect(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video -> {:ok, []} end)
    stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

    assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)

    assert File.read!(target) == "1\n00:00:01,000 --> 00:00:02,000\nProvider FR\n\n"
    assert %{tracks: %{"fr" => %{origin: "opensubtitles_id"}}} = Manifest.read(video)
  end

  test "fetch_missing/2 remains a movies wrapper", %{video: video} do
    Application.put_env(:cinder, Cinder.Subtitles.Provider.OpenSubtitles, languages: "")
    assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video)
  end

  test "subtitle publication rejects a library parent replaced by a symlink after staging", %{
    video: video,
    tmp_dir: tmp
  } do
    Application.put_env(:cinder, :filesystem, Cinder.Test.BarrierFilesystem)
    parent = Path.dirname(video)
    outside = Path.join(tmp, "outside")
    target = Subtitles.sidecar_path(video, "fr")
    File.mkdir_p!(outside)

    Application.put_env(:cinder, :filesystem_barrier, %{
      owner: self(),
      operation: :rename_exclusive,
      phase: :before,
      contains: ".cinder-subtitle-sync-cas-",
      once: true
    })

    expect(Cinder.Subtitles.ProviderMock, :search, fn _criteria -> {:ok, [result(1, "fr")]} end)

    expect(Cinder.Subtitles.ProviderMock, :download, fn 1 ->
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nsubtitle\n\n"}
    end)

    stub(Cinder.Library.MediaServerMock, :scan, fn _kind -> :ok end)

    task = Task.async(fn -> Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies) end)

    assert_receive {:filesystem_barrier, pid, ref, :rename_exclusive, _staged},
                   DiskTask.timeout_ms()

    File.rename!(parent, parent <> ".old")
    File.ln_s!(outside, parent)

    log =
      capture_log(fn ->
        send(pid, {ref, :continue})
        assert DiskTask.await(task) == :ok
      end)

    assert log =~ "subtitle write failed for"
    assert log =~ "{:error, :eloop}"
    assert File.ls!(outside) == []
    refute File.exists?(Path.join(parent <> ".old", Path.basename(target)))
  end

  test "subtitle rollback refuses an outside path after the library parent becomes a symlink",
       %{video: video, tmp_dir: tmp} do
    Application.put_env(:cinder, :filesystem, Cinder.Test.BarrierFilesystem)
    parent = Path.dirname(video)
    outside = Path.join(tmp, "outside")
    target = Subtitles.sidecar_path(video, "fr")
    outside_target = Path.join(outside, Path.basename(target))
    put!(outside_target, "outside subtitle")

    Application.put_env(:cinder, :filesystem_barrier, %{
      owner: self(),
      operation: :write_exclusive,
      contains: ".cinder-subtitle-manifest-"
    })

    expect(Cinder.Subtitles.ProviderMock, :search, fn _criteria -> {:ok, [result(1, "fr")]} end)

    expect(Cinder.Subtitles.ProviderMock, :download, fn 1 ->
      {:ok, "1\n00:00:01,000 --> 00:00:02,000\nnew subtitle\n\n"}
    end)

    deny(Cinder.Library.MediaServerMock, :scan, 1)

    task = Task.async(fn -> Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies) end)

    assert_receive {:filesystem_barrier, pid, ref, :write_exclusive, manifest_temporary},
                   DiskTask.timeout_ms()

    assert File.exists?(target)
    assert String.contains?(manifest_temporary, ".cinder-subtitle-manifest-")

    File.rename!(parent, parent <> ".old")
    File.ln_s!(outside, parent)

    log =
      capture_log(fn ->
        send(pid, {ref, :continue})
        assert DiskTask.await(task) == :ok
      end)

    assert log =~ "subtitle rollback failed for #{target}"
    assert log =~ "subtitle provenance write failed for"
    assert File.read!(outside_target) == "outside subtitle"
  end

  defp result(file_id, language, overrides \\ []) do
    Map.merge(
      %{
        file_id: file_id,
        language: language,
        downloads: 1,
        hearing_impaired: false,
        ai_translated: false,
        moviehash_match: false
      },
      Map.new(overrides)
    )
  end

  defp put!(path, content) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp put_manifest!(video, manifest), do: put!(Manifest.path(video), Jason.encode!(manifest))

  # A hash-verified French sidecar with a sync record, as a finished sweep leaves it. Returns the
  # manifest's bytes.
  defp put_verified_track!(video, moviehash) do
    put!(Subtitles.sidecar_path(video, "fr"), "1\n00:00:01,000 --> 00:00:02,000\nBonjour\n\n")

    sync = %{
      status: "aligned",
      method: "audio",
      moviehash: moviehash,
      source_sha256: String.duplicate("a", 64),
      applied_sha256: String.duplicate("b", 64),
      offset_ms: 1_000,
      rate: 1.0,
      score: 42.5,
      reason: nil
    }

    put_manifest!(video, %{
      video_moviehash: moviehash || "0123456789abcdef",
      tracks: %{"fr" => %{origin: "opensubtitles_hash", file: "M.fr.srt", sync: sync}}
    })

    File.read!(Manifest.path(video))
  end

  defp target(video), do: Subtitles.sidecar_path(video, "fr")

  # The moviehash `put_moviehash!(131_072)` gives the video.
  defp moviehash, do: Moviehash.compute(131_072, @zeros, @zeros)

  # A French embedded sidecar as a commit before #1072 left it. `recorded` holds what its entry
  # records besides its origin, file and hash: `source_moviehash`, `source_track`, a sync record.
  defp put_embedded!(video, content, recorded) do
    put!(target(video), content)

    entry =
      Map.merge(
        %{
          origin: "embedded",
          file: Path.basename(target(video)),
          managed_sha256: digest(content)
        },
        Map.new(recorded)
      )

    put_manifest!(video, %{
      video_moviehash: recorded[:source_moviehash],
      tracks: %{"fr" => entry}
    })
  end

  defp removal_log(video) do
    log =
      capture_log(fn ->
        assert :ok = Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies)
      end)

    refute log =~ "crashed"
    log
  end

  defp put_moviehash!(size) do
    stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ -> {:ok, {size, @zeros, @zeros}} end)
  end

  defp track(index, language, overrides \\ []) do
    Map.merge(
      %{index: index, language: language, default?: false, forced?: false, packet_count: 50},
      Map.new(overrides)
    )
  end

  # Long enough to be the video's own track (`Cinder.Subtitles.OwnTrack`).
  defp own_track(index, language, overrides \\ []),
    do: track(index, language, Keyword.put_new(overrides, :packet_count, 900))

  # The two whole-file reads, each reported to the test: listing the tracks (`probe`) and
  # extracting one (`contents` maps a track index to the extraction's result).
  defp stub_reads(video, probe, contents) do
    test = self()

    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video ->
      send(test, :probe)
      probe
    end)

    stub(Cinder.Library.MediaInfoMock, :extract_subtitle, fn ^video, index ->
      send(test, {:extract, index})
      Map.fetch!(contents, index)
    end)
  end

  # A file with no default track, which leaves the sidecars as the only translation source.
  defp stub_default_track(video, :none), do: stub_reads(video, {:ok, []}, %{})

  # `Cinder.Library.Sidecars` keeps the order the disk lists a folder in; this lists `path` first.
  defp list_first(path) do
    stub(Cinder.Library.FilesystemMock, :find_files, fn dir ->
      with {:ok, entries} <- Disk.find_files(dir),
           do: {:ok, Enum.sort_by(entries, fn {entry, _size} -> entry != path end)}
    end)
  end

  # Each read of `path` answers its `results` in turn, then the last one again; `:disk` reads the
  # file. Every read is reported to the test, as the setup's stub reports it.
  defp stub_reads_of(path, results) do
    test = self()
    results = start_supervised!({Agent, fn -> results end}, id: {:reads, path})

    stub(Cinder.Library.FilesystemMock, :read, fn read_path ->
      send(test, {:read, read_path})
      result = if read_path == path, do: Agent.get_and_update(results, &next_read/1), else: :disk
      if result == :disk, do: Disk.read(read_path), else: result
    end)
  end

  defp next_read([result]), do: {result, [result]}
  defp next_read([result | rest]), do: {result, rest}

  # `path` appears with `content` when the sidecars are listed, after the fetch found it missing.
  defp appear_on_listing(path, content) do
    stub(Cinder.Library.FilesystemMock, :find_files, fn dir ->
      if not File.exists?(path), do: put!(path, content)
      Disk.find_files(dir)
    end)
  end

  # A translation is reported, not denied: a mock that raises lands in fetch_one/6's rescue.
  # `result` is what the translator answers, `:ok` its input lines back.
  defp stub_translate(result \\ :ok) do
    test = self()

    stub(Cinder.Subtitles.TranslatorMock, :translate, fn lines, language ->
      send(test, {:translate, language})
      if result == :ok, do: {:ok, lines}, else: result
    end)
  end

  # One sweep's fetch for `video`: the reads and media-server scans it made, in order. A crash
  # inside the fetch is logged and swallowed, so the log is checked for one.
  defp effects(criteria, video) do
    log = capture_log(fn -> assert :ok = Subtitles.fetch_missing(criteria, video, :movies) end)
    refute log =~ "crashed"
    drain_effects([])
  end

  # A timing rejection logs at info, below the test env's :warning level. The level comes back on
  # exit, which runs even for a test ExUnit killed.
  defp info_log(fun) do
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: :warning) end)
    capture_log(fun)
  end

  defp drain_effects(acc) do
    receive do
      :probe -> drain_effects([:probe | acc])
      {:extract, _index} = read -> drain_effects([read | acc])
      {:scan, _kind} = scan -> drain_effects([scan | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp fail_manifest_writes do
    stub(Cinder.Library.FilesystemMock, :write_exclusive, fn path, content ->
      if String.contains?(path, ".cinder-subtitle-manifest-"),
        do: {:error, :eio},
        else: Disk.write_exclusive(path, content)
    end)
  end

  defp digest(content), do: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
end
