defmodule Cinder.SubtitlesTest do
  # Every test runs against a real movies library in a temp directory: `FilesystemMock` delegates
  # to `Disk` (`Mox.stub_with/2`), so a published sidecar goes through the real rooted helper,
  # and a test overrides only the call it is about (the video's moviehash, a failing write).
  use Cinder.DataCase, async: false

  import Cinder.Test.BarrierFilesystem, only: [fail_in_order: 1, fail_once: 1]
  import Mox
  import ExUnit.CaptureLog

  alias Cinder.ConfigCase
  alias Cinder.Library.Filesystem.Disk
  alias Cinder.Subtitles
  alias Cinder.Subtitles.DownloadRejection
  alias Cinder.Subtitles.Manifest
  alias Cinder.Subtitles.Moviehash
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

  describe "the video's own track" do
    setup do
      Application.put_env(:cinder, :media_info, Cinder.Library.MediaInfoMock)

      stub(Cinder.Library.FilesystemMock, :moviehash_data, fn _ ->
        {:ok, {131_072, @zeros, @zeros}}
      end)

      :ok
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

    # A forced sidecar holds only the lines the audio does not carry, as a forced track does.
    test "never takes M.fr.forced.srt as a source for a missing target", %{video: video} do
      sidecar = Path.join(Path.dirname(video), "M.fr.forced.srt")
      put!(sidecar, @srt)
      stub_default_track(video, :none)
      stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
      stub_translate()

      assert effects(%{imdb_id: "tt1"}, video) == [:probe]
      refute_received {:read, ^sidecar}
      refute_received {:translate, _language}
      refute File.exists?(Subtitles.sidecar_path(video, "fr"))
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

  # #2237: each row is a file whose search finds nothing, with what the fetch must write. A track is
  # `{language, cue count, flags}`, its index its place in the row, and its content names it, so the
  # sidecar tells which one it came from. `wrote: {:embedded, index}` or `{:translated, source}`
  # with the track's index or `:sidecar`. `nil` is no target, `:kept` the bytes of the one `held:`.
  @sparse_rows [
    # A sparse track is passed over, and the default track is translated.
    %{tracks: [{"eng", 500, [:default?]}, {"fre", 2, []}], wrote: {:translated, 1}},
    %{
      tracks: [{"eng", 529, [:default?, :hearing_impaired?]}, {"spa", 15, []}, {"fre", 5, []}],
      wrote: {:translated, 1}
    },
    %{tracks: [{"eng", 500, [:default?]}, {"fre", 2, []}], translator: false, wrote: nil},
    # The full track is forced: it still tells the sparse one, and is no source itself.
    %{
      tracks: [{"eng", 498, [:default?, :forced?, :hearing_impaired?]}, {"fre", 1, []}],
      sidecar: "en",
      wrote: {:translated, :sidecar}
    },
    # A sparse default track is no source either.
    %{tracks: [{"fre", 2, [:default?]}, {"eng", 500, []}], wrote: nil},
    %{
      tracks: [{"fre", 2, [:default?]}, {"eng", 500, []}],
      sidecar: "en",
      wrote: {:translated, :sidecar}
    },
    %{
      wanted: "en",
      tracks: [{"und", 1, [:default?]}, {"und", 380, [:default?]}],
      wrote: {:translated, 2}
    },
    # The next track in the language comes before a translation.
    %{
      tracks: [{"fre", 2, []}, {"fre", 150, []}, {"eng", 500, [:default?]}],
      wrote: {:embedded, 2}
    },
    # The limits: a tenth of the largest count, and 200 cues for the largest and the track.
    %{tracks: [{"eng", 500, [:default?]}, {"fre", 49, []}], wrote: {:translated, 1}},
    %{tracks: [{"eng", 500, [:default?]}, {"fre", 50, []}], wrote: {:embedded, 2}},
    %{tracks: [{"eng", 200, [:default?]}, {"fre", 2, []}], wrote: {:translated, 1}},
    %{
      tracks: [{"eng", 200, [:default?]}, {"spa", 501, []}, {"fre", 50, []}],
      wrote: {:translated, 1}
    },
    %{tracks: [{"eng", 199, [:default?]}, {"fre", 2, []}], wrote: {:embedded, 2}},
    %{tracks: [{"eng", 21_747, [:default?]}, {"fre", 199, []}], wrote: {:translated, 1}},
    %{tracks: [{"eng", 21_747, [:default?]}, {"fre", 200, []}], wrote: {:embedded, 2}},
    %{tracks: [{"eng", 21_747, [:default?]}, {"fre", 627, []}], wrote: {:embedded, 2}},
    %{tracks: [{"eng", 404, [:default?]}, {"fre", 72, []}], wrote: {:embedded, 2}},
    # No other track is full, or the count is unknown (0 or absent).
    %{
      tracks: [{"eng", 1, [:default?]}, {"eng", 182, [:hearing_impaired?]}, {"fre", 1, []}],
      wrote: {:embedded, 3}
    },
    %{tracks: [{"fre", 6, []}], wrote: {:embedded, 1}},
    %{tracks: [{"eng", 500, [:default?]}, {"fre", 0, []}], wrote: {:embedded, 2}},
    %{tracks: [{"eng", 500, [:default?]}, {"fre", nil, []}], wrote: {:embedded, 2}},
    # A sidecar written from a sparse track (`held:`) stays, also with a longer track behind it.
    # Once deleted it is not written again. One written from a longer track stays too.
    %{tracks: [{"eng", 500, [:default?]}, {"fre", 2, []}], held: 2, wrote: :kept},
    %{tracks: [{"fre", 2, []}, {"fre", 150, []}, {"eng", 500, []}], held: 1, wrote: :kept},
    %{tracks: [{"fre", 2, []}, {"fre", 150, []}, {"eng", 500, []}], held: 2, wrote: :kept},
    %{
      tracks: [{"eng", 500, [:default?]}, {"fre", 2, []}],
      held: 2,
      deleted: true,
      wrote: {:translated, 1}
    }
  ]

  test "a track with a small part of the file's dialogue is neither a sidecar nor a source",
       %{tmp_dir: tmp} do
    ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
    stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
    stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)
    stub_translate()

    for {row, number} <- Enum.with_index(@sparse_rows, 1) do
      video = Path.join(tmp, "movies/R#{number}/M.mkv")
      put!(video, "video")
      put_moviehash!(131_072 + number)
      assert {row, sparse_row_result(row, video, 131_072 + number)} == {row, row.wrote}
    end
  end

  # #2232: a download the timing check refuses is stored by its OpenSubtitles file, and no fetch
  # downloads it again while the rejection holds. The videos here have no moviehash.
  describe "a rejected OpenSubtitles download" do
    @html "<html><body>Error 503</body></html>"

    setup %{video: video} do
      ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
      stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)
      stub_reads(video, {:ok, []}, %{})
      stub_translate()
      :ok
    end

    test "is not downloaded again for 30 days, and a new rejection starts a new 30 days", %{
      video: video
    } do
      stub_provider([result(1, "fr")], %{1 => {:ok, @html}})

      assert downloads(video) == [1]
      assert downloads(video) == []

      age_rejections!(30 * 86_400 - 60)
      assert downloads(video) == []

      age_rejections!(30 * 86_400)
      assert downloads(video) == [1]
      assert downloads(video) == []
    end

    test "leaves the next result to the next fetch and fills the missing sidecar meanwhile", %{
      video: video
    } do
      put!(Subtitles.sidecar_path(video, "en"), cue("Hello"))
      results = [result(1, "fr", downloads: 2), result(2, "fr")]
      stub_provider(results, %{1 => {:ok, @html}, 2 => {:ok, cue("Bonjour")}})

      assert downloads(video) == [1]
      assert File.read!(target(video)) == cue("Hello")
      assert Manifest.read(video).tracks["fr"].origin == "translated"

      assert downloads(video) == [2]
      assert File.read!(target(video)) == cue("Bonjour")
      assert Manifest.read(video).tracks["fr"].origin == "opensubtitles_id"
    end

    # After an empty answer the fallback would replace this sidecar with the embedded track.
    test "never makes the fallback replace a sidecar that is there", %{video: video} do
      put!(target(video), cue("Bonjour"))

      put_manifest!(video, %{
        video_moviehash: nil,
        tracks: %{"fr" => %{origin: "opensubtitles_id", file: "M.fr.srt"}}
      })

      stub_reads(video, {:ok, [track(2, "fre")]}, %{2 => {:ok, cue("Track")}})
      stub_provider([result(1, "fr", moviehash_match: true)], %{1 => {:ok, @html}})

      assert downloads(video) == [1]
      assert downloads(video) == []

      # A sidecar Cinder cannot look at is not a missing one. The first `lstat` is the mode repair's.
      failure = %{operation: :lstat, source_contains: "M.fr.srt", reason: :eio}
      fail_in_order([failure, failure])
      assert downloads(video) == []

      refute_received {:extract, _index}
      assert File.read!(target(video)) == cue("Bonjour")
      assert Manifest.read(video).tracks["fr"].origin == "opensubtitles_id"
    end

    test "is not a download that failed, which the next fetch tries again", %{video: video} do
      put!(Subtitles.sidecar_path(video, "en"), cue("Hello"))

      for error <- [{:http, 500}, :quota_exceeded] do
        stub_provider([result(1, "fr")], %{1 => {:error, error}})

        assert downloads(video) == [1]
        assert downloads(video) == [1]
      end

      refute_received {:translate, _language}
      refute File.exists?(target(video))
      assert Repo.all(DownloadRejection) == []
    end
  end

  # Each source a sidecar is written from (#2232). A copy and a translation fill a missing one only.
  # The manifest manages the language, so it alone would not keep the placed file.
  test "a fetch replaces the sidecar it found, not one placed while it read its source", %{
    tmp_dir: tmp
  } do
    ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
    stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

    for {source, found?} <- [
          own_track: true,
          embedded: true,
          download: true,
          own_track: false,
          embedded: false,
          download: false,
          copy: false,
          translation: false
        ] do
      video = Path.join(tmp, "movies/#{source}-#{found?}/M.mkv")
      put!(video, "video")
      managed = %{"fr" => %{origin: "opensubtitles_id", file: "M.fr.srt"}}
      put_manifest!(video, %{video_moviehash: nil, tracks: managed})
      if found?, do: put!(target(video), cue("Found"))
      place = fn -> if not found?, do: put!(target(video), cue("Placed")) end
      criteria = stub_source(source, video, place)

      capture_log(fn -> assert :ok = Subtitles.fetch_missing(criteria, video, :movies) end)
      written = if found?, do: cue("Source"), else: cue("Placed")
      assert {source, File.read!(target(video))} == {source, written}
    end
  end

  test "marking a sidecar whose check fails keeps the record of its download", %{video: video} do
    put!(target(video), cue("Bonjour"))
    managed = %{"fr" => %{origin: "opensubtitles_id", file: "M.fr.srt"}}
    put_manifest!(video, %{video_moviehash: nil, tracks: managed})
    fail_once(%{operation: :lstat, source_contains: "M.fr.srt", reason: :eio})

    capture_log(fn -> Subtitles.mark_release_sidecars(video, ["fr"]) end)
    assert Manifest.read(video).tracks["fr"].origin == "opensubtitles_id"
  end

  # #2232: `{the default French track's cues, the cues of each sidecar, the lines translated}`. The
  # sidecars are in languages other than the wanted English. A drawing cue does not count.
  @default_or_sidecar_rows [
    {95, [1_899], 1_899},
    {95, [191], 191},
    {95, [190], 95},
    {95, [100, 300], 300},
    {95, [{:drawings, 500}], 95},
    {0, [1_899], 95},
    {nil, [1_899], 95}
  ]

  test "a default track under half the cues of a sidecar is not the translation source", %{
    tmp_dir: tmp
  } do
    ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "en")
    ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
    stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)
    stub_provider([], %{})
    test = self()

    # `fr` before `de`, so the sidecar of 100 cues is listed before the one of 300.
    stub(Cinder.Library.FilesystemMock, :find_files, fn dir ->
      with {:ok, files} <- Disk.find_files(dir), do: {:ok, Enum.sort(files, :desc)}
    end)

    stub(Cinder.Subtitles.TranslatorMock, :translate, fn lines, "en" ->
      send(test, {:lines, length(lines)})
      {:ok, lines}
    end)

    for {{count, sidecars, lines} = row, number} <- Enum.with_index(@default_or_sidecar_rows) do
      video = Path.join(tmp, "movies/D#{number}/M.mkv")
      put!(video, "video")
      default = track(2, "fre", default?: true, packet_count: count)
      default = if count, do: default, else: Map.delete(default, :packet_count)
      stub_reads(video, {:ok, [default]}, %{2 => {:ok, cues(95)}})

      for {cues, language} <- Enum.zip(sidecars, ["fr", "de"]),
          do: put!(Subtitles.sidecar_path(video, language), cues(cues))

      extracted = for {:extract, index} <- effects(%{imdb_id: "tt1"}, video), do: index
      assert_received {:lines, sent}
      assert {row, sent, extracted} == {row, lines, if(lines == 95, do: [2], else: [])}
    end
  end

  # #1434: a track the base language of a wanted code with a subtag takes is a tolerated match, so
  # the local fallback extracts it once the search finds nothing.
  test "a wanted pt-br extracts a lone non-forced por track when the search finds nothing", %{
    video: video
  } do
    ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: "pt-br")
    ConfigCase.put_env(:media_info, Cinder.Library.MediaInfoMock)
    test_pid = self()
    stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, []} end)
    stub(Cinder.Library.MediaServerMock, :scan, fn :movies -> :ok end)

    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video ->
      {:ok, [%{index: 2, language: "por", default?: false, forced?: false}]}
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

    assert File.read!(Subtitles.sidecar_path(video, "pt-br")) ==
             "1\n00:00:01,000 --> 00:00:02,000\nTrack SRT\n\n"

    assert %{tracks: %{"pt-br" => %{origin: "embedded"}}} = Manifest.read(video)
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

  # What the fetch of one `@sparse_rows` row wrote, in the form of its `wrote:`.
  defp sparse_row_result(row, video, size) do
    language = Map.get(row, :wanted, "fr")
    target = Subtitles.sidecar_path(video, language)
    ConfigCase.put_config(Cinder.Subtitles.Provider.OpenSubtitles, languages: language)
    stub(Cinder.Subtitles.TranslatorMock, :configured?, fn -> Map.get(row, :translator, true) end)
    tracks = row.tracks |> Enum.with_index(1) |> Enum.map(&row_track/1)
    stub_reads(video, {:ok, tracks}, Map.new(tracks, &{&1.index, {:ok, cue(&1.index)}}))
    if row[:sidecar], do: put!(Subtitles.sidecar_path(video, row.sidecar), cue(:sidecar))
    if row[:held], do: put_held!(row, video, size)

    extracted = for {:extract, index} <- effects(%{imdb_id: "tt1"}, video), do: index
    origin = get_in(Manifest.read(video).tracks, [language, :origin])
    translated? = received_translate?()

    case {File.read(target), extracted, translated?} do
      {{:error, :enoent}, [], false} -> nil
      {{:ok, content}, extracted, _} -> written(content, extracted, origin, translated?)
    end
  end

  # The sidecar's content names its source, and the reads, the translator call and the recorded
  # origin must agree with it.
  defp written(content, extracted, origin, translated?) do
    sources = [:held, :sidecar | extracted]

    case {Enum.find(sources, &(content == cue(&1))), extracted, origin, translated?} do
      {:held, [], "embedded", false} -> :kept
      {:sidecar, [], "translated", true} -> {:translated, :sidecar}
      {index, [index], "translated", true} -> {:translated, index}
      {index, [index], "embedded", false} -> {:embedded, index}
    end
  end

  defp row_track({{language, count, flags}, index}) do
    track = track(index, language, [packet_count: count] ++ Enum.map(flags, &{&1, true}))
    if count, do: track, else: Map.delete(track, :packet_count)
  end

  defp put_held!(row, video, size) do
    moviehash = Moviehash.compute(size, @zeros, @zeros)
    put_embedded!(video, cue(:held), source_moviehash: moviehash, source_track: row.held)
    if row[:deleted], do: File.rm!(target(video))
  end

  defp received_translate? do
    receive do
      {:translate, _language} -> true
    after
      0 -> false
    end
  end

  defp cue(text), do: "1\n00:00:01,000 --> 00:00:02,000\n#{text}\n\n"

  defp cues({:drawings, count}), do: cues(count, "m 0 0 l 100 0 100 100")
  defp cues(count), do: cues(count, "Line")

  defp cues(count, text) do
    Enum.map_join(1..count, fn number ->
      [hours, minutes, seconds] =
        for unit <- [3_600, 60, 1],
            do: number |> div(unit) |> rem(60) |> to_string() |> String.pad_leading(2, "0")

      "#{number}\n#{hours}:#{minutes}:#{seconds},000 --> #{hours}:#{minutes}:#{seconds},500\n" <>
        "#{text}\n\n"
    end)
  end

  # Every search answers `results`, and each download is reported and answered from `files`.
  defp stub_provider(results, files) do
    test = self()
    stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, results} end)

    stub(Cinder.Subtitles.ProviderMock, :download, fn file_id ->
      send(test, {:download, file_id})
      Map.fetch!(files, file_id)
    end)
  end

  # Makes `source` the one a fetch writes `fr` from, runs `place` as it is read, or as its lines
  # are translated, and returns the criteria of that fetch.
  defp stub_source(source, video, place) do
    read = fn ->
      place.()
      {:ok, cue("Source")}
    end

    tracks =
      case source do
        :own_track -> [own_track(2, "fre")]
        :embedded -> [track(2, "fre")]
        _other -> []
      end

    if source == :copy, do: put!(Subtitles.sidecar_path(video, "fre"), cue("Source"))
    if source == :translation, do: put!(Subtitles.sidecar_path(video, "en"), cue("Hello"))
    results = if source == :download, do: [result(1, "fr", moviehash_match: true)], else: []

    stub(Cinder.Library.MediaInfoMock, :subtitle_tracks, fn ^video -> {:ok, tracks} end)
    stub(Cinder.Library.MediaInfoMock, :extract_subtitle, fn ^video, 2 -> read.() end)
    stub(Cinder.Subtitles.ProviderMock, :search, fn _ -> {:ok, results} end)
    stub(Cinder.Subtitles.ProviderMock, :download, fn 1 -> read.() end)

    stub(Cinder.Library.FilesystemMock, :read, fn path ->
      if String.ends_with?(path, ".fre.srt"), do: place.()
      Disk.read(path)
    end)

    stub(Cinder.Subtitles.TranslatorMock, :translate, fn lines, "fr" ->
      place.()
      {:ok, lines}
    end)

    if source == :own_track,
      do: %{imdb_id: "tt1", embedded_subtitles: ["fre"]},
      else: %{imdb_id: "tt1"}
  end

  # The files one fetch downloads, in order.
  defp downloads(video) do
    log =
      capture_log(fn -> Subtitles.fetch_missing(%{imdb_id: "tt1"}, video, :movies) end)

    refute log =~ "crashed"
    drain_downloads([])
  end

  defp drain_downloads(acc) do
    receive do
      {:download, file_id} -> drain_downloads([file_id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp age_rejections!(seconds) do
    rejected_at = DateTime.add(DateTime.utc_now(:second), -seconds)
    assert {1, _} = Repo.update_all(DownloadRejection, set: [rejected_at: rejected_at])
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

  defp drain_effects(acc) do
    receive do
      :probe -> drain_effects([:probe | acc])
      {:extract, _index} = read -> drain_effects([read | acc])
      {:scan, _kind} = scan -> drain_effects([scan | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp digest(content), do: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
end
