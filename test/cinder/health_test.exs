defmodule Cinder.HealthTest do
  use Cinder.DataCase, async: false

  import Mox
  import Cinder.ConfigCase, only: [put_env: 2, restore_env_on_exit: 1]

  alias Cinder.Health
  alias Cinder.Library.SidecarQuarantine
  alias Cinder.Test.BarrierFilesystem
  alias Cinder.Test.DiskTask
  alias Cinder.Test.Rendezvous

  setup :verify_on_exit!

  setup do
    roots = [:books_library_path, :audiobooks_library_path]
    restore_env_on_exit(roots)
    Enum.each(roots, &Application.delete_env(:cinder, &1))
  end

  defp stub_books_providers do
    stub(Cinder.Books.PrimaryMetadataMock, :provider, fn -> :openlibrary end)
    stub(Cinder.Books.SecondaryMetadataMock, :provider, fn -> :hardcover end)
  end

  defp stub_check_all_services do
    stub(Cinder.Catalog.TMDBMock, :health, fn -> :ok end)
    stub(Cinder.Acquisition.IndexerMock, :health, fn -> :ok end)
    stub_books_providers()
    stub(Cinder.Books.PrimaryMetadataMock, :health, fn -> :ok end)
    stub(Cinder.Books.SecondaryMetadataMock, :health, fn -> :ok end)
    stub(Cinder.Download.ClientMock, :health, fn -> {:error, :econnrefused} end)
    stub(Cinder.Download.SabnzbdClientMock, :health, fn -> :ok end)
    stub(Cinder.Library.MediaServerMock, :health, fn -> :ok end)
    stub_plex_signin()
    stub(Cinder.Library.AudiobookServerMock, :health, fn -> :ok end)
    stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
    stub(Cinder.Library.FilesystemMock, :write_exclusive, fn _, _ -> :ok end)
    stub(Cinder.Library.FilesystemMock, :rm, fn _ -> :ok end)
  end

  # config/test.exs configures Plex, so the `plex_signin` row runs its probe.
  defp stub_plex_signin do
    stub(Cinder.Accounts.PlexAuthMock, :account, fn _token, _opts -> {:ok, %{id: 1}} end)
    stub(Cinder.Accounts.PlexAuthMock, :server_machine_id, fn _opts -> {:ok, "machine-1"} end)

    stub(Cinder.Accounts.PlexAuthMock, :server_share_ids, fn _token, _id, _opts -> {:ok, []} end)
  end

  defp row(rows, id), do: Enum.find(rows, &(&1.id == id))

  defp sleep_ok(ms) do
    Process.sleep(ms)
    :ok
  end

  # Runs `call`, a check that a hung probe holds past its 200 ms budget, and returns the check's
  # result. Each such probe holds 10 s before it answers. The check kills it at the budget. The
  # upper bound sits 5 s past that budget, the house bound for a wall-clock load flake
  # (docs/agents/ci.md "Wall-clock tests"). The 10 s hold sits above that bound: a check that
  # waits the probe out reads its answer, or fails the bound when it reports `:timeout` only
  # after the hold. A test process running late enough to read that answer is already past the
  # bound, so the caller's status match adds no flake of its own (#1192).
  defp timed_at_budget(call) do
    started = System.monotonic_time(:millisecond)
    result = call.()
    elapsed = System.monotonic_time(:millisecond) - started

    assert elapsed >= 200
    assert elapsed < 5_200
    result
  end

  defp targets(ids), do: Enum.flat_map(ids, &Health.targets(id: &1))

  defp answer_when_told(conductor, probe) do
    send(conductor, {probe, self()})

    receive do
      :answer -> :ok
    end
  end

  # Holds the tmdb probe until the indexer probe is gone. When nothing kills the indexer within
  # 10 s, it has the indexer answer first, long past a shrunk budget, then releases tmdb. An
  # indexer killed before it reaches its stub never reports, so tmdb goes free after 10 s.
  defp answer_indexer_late do
    receive do
      {:indexer, indexer} ->
        ref = Process.monitor(indexer)

        receive do
          {:DOWN, ^ref, :process, _pid, _reason} -> :ok
        after
          10_000 ->
            send(indexer, :answer)

            receive do
              {:DOWN, ^ref, :process, _pid, _reason} -> :ok
            end
        end
    after
      10_000 -> :ok
    end

    receive do
      {:tmdb, tmdb} -> send(tmdb, :answer)
    end
  end

  describe "targets/1" do
    test "every probe target has one unique id and sits in a settings group, in group order" do
      targets = Health.targets()
      ids = Enum.map(targets, & &1.id)
      group_order = Enum.map(Cinder.Settings.groups(), &elem(&1, 0))

      assert ids == Enum.uniq(ids)
      assert Enum.all?(ids, &(&1 =~ ~r/^[a-z][a-z0-9_]*$/))
      assert Enum.all?(targets, &(&1.group in group_order))

      positions = Enum.map(targets, &Enum.find_index(group_order, fn g -> g == &1.group end))
      assert positions == Enum.sort(positions)
    end

    test "lists each group's Test buttons, the books providers included" do
      ids = &(Health.targets(group: &1) |> Enum.map(fn target -> target.id end))

      assert ids.(:tmdb) == ["tmdb"]
      assert ids.(:indexer) == ["indexer"]
      assert ids.(:migration) == ["radarr", "sonarr", "readarr"]
      assert ids.(:download) == ["torrent", "usenet"]
      assert ids.(:media_server) == ["media_server", "plex_signin"]
      assert ids.(:audiobook_server) == ["audiobook_server"]

      assert ids.(:library) ==
               [
                 "movies_library",
                 "tv_library",
                 "ebook_library",
                 "audiobook_library",
                 "media_info"
               ]

      assert ids.(:subtitles) == ["subtitles"]
      assert ids.(:books) == ["openlibrary", "hardcover"]
      assert ids.(:notifications) == ["discord"]
      assert ids.(:releases) == []
    end

    test "setup requires TMDB, the indexer, the media server and every library root, plus one download client" do
      ids = &(Health.targets(setup: &1) |> Enum.map(fn target -> target.id end))

      assert ids.(:required) == [
               "tmdb",
               "indexer",
               "media_server",
               "movies_library",
               "tv_library",
               "ebook_library",
               "audiobook_library"
             ]

      assert ids.(:any) == ["torrent", "usenet"]
    end

    test "the dashboard names the adapter only where the operator picks it" do
      ids = Enum.map(Health.targets(names_adapter: true), & &1.id)

      assert ids == ["indexer", "torrent", "usenet", "media_server"]
    end

    test "every production books provider has a target" do
      for provider <- [Cinder.Books.Metadata.OpenLibrary, Cinder.Books.Metadata.Hardcover] do
        assert [%{probe: {:books_metadata, _}}] =
                 Health.targets(probe: {:books_metadata, provider.provider()})
      end
    end
  end

  describe "check/1" do
    test "an id no target has is :unknown_target" do
      for id <- ["nope", "", "tmdb "], do: assert(Health.check(id) == {:error, :unknown_target})
    end

    test "probes the configured adapter of each service target" do
      stub(Cinder.Catalog.TMDBMock, :health, fn -> :ok end)
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> {:error, :down} end)
      stub(Cinder.Library.MediaServerMock, :health, fn -> :ok end)
      stub(Cinder.Library.AudiobookServerMock, :health, fn -> {:warning, :slow} end)
      stub(Cinder.Download.ClientMock, :health, fn -> :ok end)
      stub(Cinder.Download.SabnzbdClientMock, :health, fn -> {:error, :econnrefused} end)

      assert Health.check("tmdb") == :ok
      assert Health.check("indexer") == {:error, :down}
      assert Health.check("media_server") == :ok
      assert Health.check("audiobook_server") == {:warning, :slow}
      assert Health.check("torrent") == :ok
      assert Health.check("usenet") == {:error, :econnrefused}
    end

    test "a service with no adapter configured is not configured" do
      put_env(:audiobook_server, nil)
      put_env(:download_clients, %{usenet: Cinder.Download.SabnzbdClientMock})

      assert Health.check("audiobook_server") == {:error, :not_configured}
      assert Health.check("torrent") == {:error, :not_configured}
    end

    test "probes the books provider whose provider/0 matches the target" do
      stub_books_providers()
      stub(Cinder.Books.PrimaryMetadataMock, :health, fn -> :ok end)
      stub(Cinder.Books.SecondaryMetadataMock, :health, fn -> {:error, :timeout} end)

      assert Health.check("openlibrary") == :ok
      assert Health.check("hardcover") == {:error, :timeout}
    end

    test "a books provider no configured adapter answers to is not configured" do
      stub(Cinder.Books.PrimaryMetadataMock, :provider, fn -> :openlibrary end)
      stub(Cinder.Books.SecondaryMetadataMock, :provider, fn -> :openlibrary end)
      stub(Cinder.Books.PrimaryMetadataMock, :health, fn -> :ok end)

      assert Health.check("hardcover") == {:error, :not_configured}
    end

    test "a probe exceeding the timeout budget reports :timeout once the budget expires" do
      put_env(:health_probe_timeout_ms, 200)
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> sleep_ok(10_000) end)

      started = System.monotonic_time(:millisecond)
      assert Health.check("indexer") == {:error, :timeout}
      elapsed = System.monotonic_time(:millisecond) - started

      # The check gives up at the 200 ms budget. The upper bound sits 5 s past it, the house bound
      # for a wall-clock load flake (docs/agents/ci.md "Wall-clock tests"). Waited out, the probe
      # answers `:ok` after 10 s, above that bound: a check that waits it out reads that `:ok`, or
      # fails the bound when it reports `:timeout` only after the hold. A test process running
      # late enough to read that `:ok` is already past the bound, so the status match adds no
      # flake of its own.
      assert elapsed >= 200
      assert elapsed < 5_200
    end

    test "a map budget applies the entry for the checked target's id, and the default elsewhere" do
      put_env(:health_probe_timeout_ms, %{"indexer" => 200})
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> sleep_ok(10_000) end)
      # Past the indexer's 200 ms, so only a budget of its own lets it answer.
      stub(Cinder.Catalog.TMDBMock, :health, fn -> sleep_ok(300) end)

      assert timed_at_budget(fn -> Health.check("indexer") end) == {:error, :timeout}
      assert Health.check("tmdb") == :ok
    end

    test "a failure while resolving the adapter is an error status, never a raise" do
      stub(Cinder.Books.PrimaryMetadataMock, :provider, fn -> raise "boom" end)

      assert {:error, %RuntimeError{message: "boom"}} = Health.check("openlibrary")
    end

    test "probes each configured migration source" do
      expect(Cinder.Library.RadarrMigrationSourceMock, :health, fn -> :ok end)
      expect(Cinder.Library.SonarrMigrationSourceMock, :health, fn -> {:error, :down} end)
      expect(Cinder.Library.ReadarrMigrationSourceMock, :health, fn -> :ok end)

      assert Health.check("radarr") == :ok
      assert Health.check("sonarr") == {:error, :down}
      assert Health.check("readarr") == :ok
    end

    test "a migration source outside the configured map is not configured" do
      put_env(:migration_sources, %{})

      assert Health.check("radarr") == {:error, :not_configured}
    end

    test "validates the Discord webhook (GET)" do
      Req.Test.stub(Cinder.DiscordStub, fn conn -> Req.Test.json(conn, %{"id" => "1"}) end)
      assert :ok = Health.check("discord")
    end

    test "subtitles are not configured with no api key" do
      # Deliberately no config mutation: the check reads the *resolved* :subtitles_provider
      # (Cinder.Subtitles.ProviderMock in test — config/test.exs), which never has an :api_key
      # configured, so this is already :not_configured. Mutating the real
      # Cinder.Subtitles.Provider.OpenSubtitles module's global Application env here raced this
      # suite against Cinder.Subtitles.Provider.OpenSubtitlesTest (async: true), which relies on
      # that module's config (req_options' Req.Test plug) staying intact for the whole run — the
      # window let real requests through to the live OpenSubtitles.com API.
      assert Health.check("subtitles") == {:error, :not_configured}
    end

    test "media info is not configured when ffprobe verification is disabled" do
      # config/test.exs sets `media_info: nil` for the whole suite. The "delegates to the
      # configured impl's health/0" path is covered in ffprobe_test.exs (async: false), which
      # already owns mutating :ffprobe_bin/:media_info safely.
      assert Health.check("media_info") == {:error, :not_configured}
    end

    test "a library root is :ok when the library dir is writable" do
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
      stub(Cinder.Library.FilesystemMock, :write_exclusive, fn _, _ -> :ok end)
      stub(Cinder.Library.FilesystemMock, :rm, fn _ -> :ok end)

      assert Health.check("movies_library") == :ok
      assert Health.check("tv_library") == :ok
    end

    test "a library root surfaces a filesystem error" do
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> {:error, :eacces} end)

      assert Health.check("movies_library") == {:error, :eacces}
      assert Health.check("tv_library") == {:error, :eacces}
    end

    test "an unset library root is not configured" do
      assert Health.check("ebook_library") == {:error, :not_configured}
    end

    # Each kind's probe writes into the root its own definition targets (ebooks: books_library_path),
    # and a blank root reads as unset there too, as the importer reads it.
    test "each kind's library probe checks that kind's configured root" do
      parent = self()

      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn path ->
        send(parent, {:mkdir_p, path})
        :ok
      end)

      stub(Cinder.Library.FilesystemMock, :write_exclusive, fn _, _ -> :ok end)
      stub(Cinder.Library.FilesystemMock, :rm, fn _ -> :ok end)

      for {id, key} <- [
            {"movies_library", :movies_library_path},
            {"tv_library", :tv_library_path},
            {"ebook_library", :books_library_path},
            {"audiobook_library", :audiobooks_library_path}
          ] do
        put_env(key, "/srv/probe/#{key}")
        assert Health.check(id) == :ok
        assert_received {:mkdir_p, path}
        assert path == "/srv/probe/#{key}"

        put_env(key, "  ")
        assert Health.check(id) == {:error, :not_configured}
      end
    end

    test "an existing, unwritable library directory is unhealthy" do
      # mkdir_p on an existing directory always returns :ok even when the app cannot create
      # files or subdirectories in it (a read-only mount, a Docker UID/GID mismatch) — the
      # writability check must go further than that.
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
      stub(Cinder.Library.FilesystemMock, :write_exclusive, fn _, _ -> {:error, :eacces} end)
      stub(Cinder.Library.FilesystemMock, :rm, fn _ -> {:error, :enoent} end)
      assert Health.check("movies_library") == {:error, :eacces}
    end

    test "a library root check removes its disposable probe entry" do
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)

      parent = self()

      expect(Cinder.Library.FilesystemMock, :write_exclusive, fn path, "" ->
        send(parent, {:fs, :write_exclusive, path})
        :ok
      end)

      expect(Cinder.Library.FilesystemMock, :rm, fn path ->
        send(parent, {:fs, :rm, path})
        :ok
      end)

      assert Health.check("movies_library") == :ok
      # The probe runs in a task, so the callbacks report here. Each `assert_received` takes the
      # oldest matching message, so this also checks the write came before the removal.
      assert_received {:fs, first, path}
      assert_received {:fs, second, ^path}
      assert {first, second} == {:write_exclusive, :rm}
    end

    # `Disk.write_exclusive/2` creates the probe with `O_EXCL` before a write, fsync or parent sync
    # can fail, and that failure keeps the file (#995).
    @tag :tmp_dir
    test "a library root check removes a probe whose create committed before the error", %{
      tmp_dir: root
    } do
      put_env(:movies_library_path, root)
      # The create can start the rooted Disk helper, which has the test-env subprocess bound.
      put_env(:health_probe_timeout_ms, DiskTask.timeout_ms())

      BarrierFilesystem.fail_once(%{
        operation: :write_exclusive,
        source_contains: ".cinder-health-probe-",
        reason: :eio,
        phase: :post_effect
      })

      assert Health.check("movies_library") == {:error, :eio}
      assert Path.wildcard(Path.join(root, ".cinder-health-probe-*"), match_dot: true) == []
    end

    # A mergerfs create whose unique-path wait fails reports the hold Cinder's own create made.
    test "a committed probe create is removed, and a failed removal keeps the create's error" do
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)

      parent = self()
      committed = {:error, {:effect_committed, "hold", %{"reason" => "EEXIST"}}}

      expect(Cinder.Library.FilesystemMock, :write_exclusive, fn path, "" ->
        send(parent, {:fs, :write_exclusive, path})
        committed
      end)

      expect(Cinder.Library.FilesystemMock, :rm, fn path ->
        send(parent, {:fs, :rm, path})
        {:error, :eio}
      end)

      assert Health.check("movies_library") == committed
      assert_received {:fs, :write_exclusive, path}
      assert_received {:fs, :rm, ^path}
    end

    test "a probe name another file already holds is never removed" do
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
      expect(Cinder.Library.FilesystemMock, :write_exclusive, fn _, "" -> {:error, :eexist} end)
      expect(Cinder.Library.FilesystemMock, :rm, 0, fn _ -> :ok end)

      assert Health.check("movies_library") == {:error, :eexist}
    end
  end

  describe "check_targets/1" do
    test "returns each target's own status by id, warnings and unwired targets included" do
      stub(Cinder.Catalog.TMDBMock, :health, fn -> :ok end)
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> {:error, :down} end)
      stub(Cinder.Library.AudiobookServerMock, :health, fn -> {:warning, :slow} end)

      targets = targets(~w(tmdb indexer audiobook_server ebook_library))

      assert Health.check_targets(targets) == %{
               "tmdb" => :ok,
               "indexer" => {:error, :down},
               "audiobook_server" => {:warning, :slow},
               "ebook_library" => {:error, :not_configured}
             }
    end

    test "the indexer target probes the module the :indexer_source env key names" do
      put_env(:indexer_source, Cinder.Acquisition.InHandIndexerMock)
      stub(Cinder.Acquisition.InHandIndexerMock, :health, fn -> :ok end)
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> {:error, :down} end)

      [target] = targets(~w(indexer))

      assert Health.check_targets([target]) == %{"indexer" => :ok}
      assert target.probe == {:env, :indexer_source}
    end

    test "a probe exceeding the timeout budget reports :timeout without holding up the others" do
      put_env(:health_probe_timeout_ms, %{"indexer" => 200})
      stub(Cinder.Catalog.TMDBMock, :health, fn -> :ok end)
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> sleep_ok(10_000) end)

      assert timed_at_budget(fn -> Health.check_targets(targets(~w(tmdb indexer))) end) == %{
               "tmdb" => :ok,
               "indexer" => {:error, :timeout}
             }
    end

    test "a map budget kills only the probe it names, and a probe it omits outlasts that budget" do
      put_env(:health_probe_timeout_ms, %{"indexer" => 200})
      parent = self()

      stub(Cinder.Acquisition.IndexerMock, :health, fn ->
        send(parent, {:indexer_probe, self()})
        sleep_ok(10_000)
      end)

      stub(Cinder.Catalog.TMDBMock, :health, fn -> sleep_ok(300) end)

      assert timed_at_budget(fn -> Health.check_targets(targets(~w(tmdb indexer))) end) == %{
               "tmdb" => :ok,
               "indexer" => {:error, :timeout}
             }

      # A loaded runner can kill the indexer before it reaches its stub, leaving no pid to check.
      # An indexer left running reaches its stub within the wait and fails the refute.
      receive do
        {:indexer_probe, probe} -> refute Process.alive?(probe)
      after
        1_000 -> :ok
      end
    end

    test "a probe that answers past its budget times out even behind a slower probe" do
      # tmdb's budget outlasts every wait of the conductor's.
      put_env(:health_probe_timeout_ms, %{"indexer" => 200, "tmdb" => 30_000})
      conductor = start_supervised!({Task, &answer_indexer_late/0})

      # Each probe answers only when the conductor says so, so no answer races a deadline.
      stub(Cinder.Catalog.TMDBMock, :health, fn -> answer_when_told(conductor, :tmdb) end)

      stub(Cinder.Acquisition.IndexerMock, :health, fn ->
        answer_when_told(conductor, :indexer)
      end)

      assert Health.check_targets(targets(~w(tmdb indexer))) == %{
               "tmdb" => :ok,
               "indexer" => {:error, :timeout}
             }
    end

    test "an integer budget applies to every probe of the sweep" do
      put_env(:health_probe_timeout_ms, 200)
      stub(Cinder.Catalog.TMDBMock, :health, fn -> sleep_ok(10_000) end)
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> sleep_ok(10_000) end)

      assert timed_at_budget(fn -> Health.check_targets(targets(~w(tmdb indexer))) end) == %{
               "tmdb" => {:error, :timeout},
               "indexer" => {:error, :timeout}
             }
    end

    test "no targets is an empty map" do
      assert Health.check_targets([]) == %{}
    end
  end

  describe "check_all/0" do
    test "returns one row per dashboard target, in settings-group order" do
      stub_check_all_services()
      rows = Health.check_all()

      # Only the Plex sign-in row carries help text.
      assert for(%{help: help} = row <- rows, help, do: {row.id, help}) == [
               {"plex_signin",
                "Checks that plex.tv returns the owner's account and who the household server " <>
                  "is shared with, for the owner's Plex token. It does not try a sign-in or " <>
                  "show what a shared user sees."}
             ]

      assert Enum.map(rows, &Map.delete(&1, :help)) == [
               %{id: "tmdb", label: "TMDB", adapter: nil, status: :ok},
               %{id: "indexer", label: "Indexers", adapter: nil, status: :ok},
               %{
                 id: "torrent",
                 label: "Torrent client",
                 adapter: "ClientMock",
                 status: {:error, :econnrefused}
               },
               %{
                 id: "usenet",
                 label: "Usenet client",
                 adapter: "SabnzbdClientMock",
                 status: :ok
               },
               %{
                 id: "media_server",
                 label: "Media server",
                 adapter: "MediaServerMock",
                 status: :ok
               },
               %{
                 id: "plex_signin",
                 label: "Plex sign-in (owner account)",
                 adapter: nil,
                 status: :ok
               },
               %{id: "audiobook_server", label: "Audiobookshelf", adapter: nil, status: :ok},
               %{id: "movies_library", label: "Movies library", adapter: nil, status: :ok},
               %{id: "tv_library", label: "TV library", adapter: nil, status: :ok},
               %{id: "openlibrary", label: "Open Library", adapter: nil, status: :ok},
               %{id: "hardcover", label: "Hardcover", adapter: nil, status: :ok}
             ]
    end

    test "a books metadata provider failure reports on its own row without affecting the others" do
      stub_check_all_services()
      stub(Cinder.Books.PrimaryMetadataMock, :health, fn -> {:error, :timeout} end)

      rows = Health.check_all()

      assert row(rows, "openlibrary").status == {:error, :timeout}
      assert row(rows, "hardcover").status == :ok
      assert row(rows, "tmdb").status == :ok
    end

    test "book library rows are omitted until their roots are configured" do
      stub_check_all_services()
      without_books = Health.check_all()

      refute row(without_books, "ebook_library")
      refute row(without_books, "audiobook_library")

      put_env(:books_library_path, "/media/books")
      with_books = Health.check_all()

      assert %{label: "Ebooks library", status: :ok} = ebook = row(with_books, "ebook_library")
      assert List.delete(with_books, ebook) == without_books
    end

    test "a download protocol with no client has no row" do
      stub_check_all_services()
      put_env(:download_clients, %{usenet: Cinder.Download.SabnzbdClientMock})

      rows = Health.check_all()

      refute row(rows, "torrent")
      assert row(rows, "usenet").status == :ok
    end

    test "the Plex sign-in row shows the probe's result, and only while Plex is configured" do
      stub_check_all_services()

      stub(Cinder.Accounts.PlexAuthMock, :server_share_ids, fn _token, _id, _opts ->
        {:error, {:plex_tv_status, 401}}
      end)

      assert row(Health.check_all(), "plex_signin").status == {:error, :token_rejected}

      for blank <- [[token: ""], [token: "test-key", url: ""]] do
        Cinder.ConfigCase.put_config(Cinder.Library.MediaServer.Plex, blank)
        refute row(Health.check_all(), "plex_signin"), inspect(blank)
        assert Health.check("plex_signin") == {:error, :not_configured}
      end
    end

    test "migration sources and Discord have Test buttons but no dashboard row" do
      stub_check_all_services()
      ids = Enum.map(Health.check_all(), & &1.id)

      for id <- ~w(radarr sonarr readarr discord), do: refute(id in ids)
    end

    test "turns a raising impl into an error row instead of crashing" do
      stub_check_all_services()
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> raise "boom" end)

      assert {:error, %RuntimeError{message: "boom"}} = row(Health.check_all(), "indexer").status
    end

    test "turns an exiting impl into an error row instead of crashing the task" do
      stub_check_all_services()
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> exit(:boom) end)

      assert {:error, {:exit, :boom}} = row(Health.check_all(), "indexer").status
    end

    test "runs probes concurrently instead of paying their sum" do
      stub_check_all_services()

      mocks = [
        Cinder.Catalog.TMDBMock,
        Cinder.Acquisition.IndexerMock,
        Cinder.Books.PrimaryMetadataMock,
        Cinder.Books.SecondaryMetadataMock,
        Cinder.Library.MediaServerMock,
        Cinder.Library.AudiobookServerMock
      ]

      # Each probe waits in its stub until all of them have arrived, which only a concurrent
      # sweep lets happen. A wall-clock bound fails on a loaded runner instead (#1046).
      rendezvous = Rendezvous.new(length(mocks))
      for mock <- mocks, do: stub(mock, :health, fn -> Rendezvous.arrive(rendezvous) end)

      Health.check_all()

      assert Rendezvous.result(rendezvous) == %{arrived: length(mocks), met: length(mocks)}
    end

    test "a probe exceeding the timeout budget reports :timeout without blocking other rows" do
      stub_check_all_services()
      put_env(:health_probe_timeout_ms, %{"indexer" => 200})
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> sleep_ok(10_000) end)

      rows = timed_at_budget(&Health.check_all/0)

      assert row(rows, "indexer").status == {:error, :timeout}
      assert row(rows, "tmdb").status == :ok
      assert row(rows, "media_server").status == :ok
    end

    test "a map budget names a row by its id, and a row it omits outlasts that budget, in order" do
      stub_check_all_services()
      put_env(:health_probe_timeout_ms, %{"indexer" => 200})
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> sleep_ok(10_000) end)
      stub(Cinder.Catalog.TMDBMock, :health, fn -> sleep_ok(300) end)

      rows = timed_at_budget(&Health.check_all/0)

      assert row(rows, "indexer").status == {:error, :timeout}
      assert row(rows, "tmdb").status == :ok
      # The indexer's deadline comes first, and its row still keeps its settings-group place.
      assert Enum.map(rows, & &1.id) ==
               ~w(tmdb indexer torrent usenet media_server plex_signin audiobook_server
                  movies_library tv_library openlibrary hardcover)
    end

    test "a map budget names a finding row by its id" do
      stub_check_all_services()
      put_env(:health_probe_timeout_ms, %{"sidecar_files" => 200})
      path = "/library/movies/Movie (2020)/.cinder-sidecar-quarantine-slow"

      :ok =
        SidecarQuarantine.record("/library/movies/Movie (2020)/Movie.en.srt", path, "occupied")

      stub(Cinder.Library.FilesystemMock, :lstat, fn ^path ->
        Process.sleep(10_000)
        {:ok, %File.Stat{}}
      end)

      rows = timed_at_budget(&Health.check_all/0)

      assert row(rows, "sidecar_files").status == {:error, :timeout}
      assert row(rows, "tmdb").status == :ok
    end

    test "a timed-out row still names the adapter the operator picked" do
      stub_check_all_services()
      put_env(:health_probe_timeout_ms, %{"torrent" => 200})
      stub(Cinder.Download.ClientMock, :health, fn -> sleep_ok(10_000) end)

      assert %{status: {:error, :timeout}, adapter: "ClientMock"} =
               row(timed_at_budget(&Health.check_all/0), "torrent")
    end

    test "surfaces a 'Sidecar files' warning row for a retained sidecar whose file still exists" do
      stub_check_all_services()
      path = "/library/movies/Movie (2020)/.cinder-sidecar-quarantine-abc123"

      :ok =
        SidecarQuarantine.record("/library/movies/Movie (2020)/Movie.en.srt", path, "occupied")

      stub(Cinder.Library.FilesystemMock, :lstat, fn ^path -> {:ok, %File.Stat{}} end)

      assert %{label: "Sidecar files", status: {:warning, {:retained_sidecars, [^path]}}} =
               row(Health.check_all(), "sidecar_files")
    end

    test "no 'Sidecar files' row when nothing is recorded" do
      stub_check_all_services()

      refute row(Health.check_all(), "sidecar_files")
    end

    # Issue #585: a row survives its own file being cleaned up by hand only until the next
    # /dashboard mount notices it's gone — no filesystem walk ever rediscovers a stale row, so
    # nothing would prune it otherwise.
    test "prunes a row whose quarantine file no longer exists and never surfaces it" do
      stub_check_all_services()
      path = "/library/movies/Movie (2020)/.cinder-sidecar-quarantine-gone"

      :ok =
        SidecarQuarantine.record("/library/movies/Movie (2020)/Movie.en.srt", path, "occupied")

      stub(Cinder.Library.FilesystemMock, :lstat, fn ^path -> {:error, :enoent} end)

      refute row(Health.check_all(), "sidecar_files")
      assert Repo.all(SidecarQuarantine) == []
    end
  end

  describe "the indexer rows (#1657)" do
    alias Cinder.Acquisition.IndexerSource.{Native, Prowlarr}
    alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
    alias Cinder.DefinitionFixtures
    alias Cinder.Indexers.Definitions

    @now ~U[2026-11-26 12:00:00Z]

    setup do
      put_env(Native, clock: fn -> @now end)
      stub_check_all_services()
      # The Prowlarr source's own probe, for the cases that select it.
      Req.Test.stub(Cinder.ProwlarrStub, &Plug.Conn.send_resp(&1, 200, "[]"))
      :ok
    end

    defp indexer!(host, overrides \\ %{}),
      do: Cinder.NewznabFixtures.indexer!(:newznab, host, overrides)

    defp ids_after_indexer(rows) do
      rows
      |> Enum.map(& &1.id)
      |> Enum.drop_while(&(&1 != "indexer"))
      |> Enum.take_while(&(&1 == "indexer" or String.starts_with?(&1, "indexer-")))
    end

    test "the indexer row names the source by its option label, and the mock by none" do
      assert row(Health.check_all(), "indexer").adapter == nil

      put_env(:indexer_source, Prowlarr)
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> flunk("the mock was probed") end)
      assert row(Health.check_all(), "indexer").adapter == {:msgid, "Prowlarr"}

      put_env(:indexer_source, Native)
      assert row(Health.check_all(), "indexer").adapter == {:msgid, "Built-in"}
    end

    test "under Native, one row per enabled indexer follows the source row, by priority" do
      put_env(:indexer_source, Native)
      ok = indexer!("ok.example", %{priority: 1})
      :written = IndexerStatus.record(ok, :success, @now)
      fresh = indexer!("fresh.example", %{priority: 2})
      rejected = indexer!("rejected.example", %{priority: 3})
      :written = IndexerStatus.record(rejected, {:rejected_credentials, {:code, 101}}, @now)
      off = indexer!("off.example", %{priority: 4})
      {:ok, _off} = Cinder.Indexers.set_enabled(nil, off.id, off.lock_version, false)

      rows = Health.check_all()

      assert ids_after_indexer(rows) ==
               ["indexer", "indexer-#{ok.id}", "indexer-#{fresh.id}", "indexer-#{rejected.id}"]

      assert row(rows, "indexer").status ==
               {:warning,
                {:native_indexers,
                 [
                   %{name: fresh.name, state: :never_checked},
                   %{name: rejected.name, state: {:credentials_rejected, {:code, 101}}}
                 ], 0, @now}}

      assert row(rows, "indexer-#{ok.id}") == %{
               id: "indexer-#{ok.id}",
               label: ok.name,
               adapter: nil,
               help: nil,
               status: :ok,
               indexer_state: {:usable, @now},
               definition_code: nil,
               checked_at: @now
             }

      assert row(rows, "indexer-#{fresh.id}").status ==
               {:warning, {:native_indexer, :never_checked, @now}}

      assert row(rows, "indexer-#{rejected.id}").status ==
               {:error, {:native_indexer, {:credentials_rejected, {:code, 101}}, @now}}
    end

    test "each state takes its colour: red for the admin, yellow while it waits, green usable" do
      put_env(:indexer_source, Native)
      flare = indexer!("flare.example", %{flaresolverr: true})
      locked = indexer!("locked.example")
      :ok = Cinder.NewznabFixtures.undecryptable!(locked)
      limited = indexer!("limit.example")
      :written = IndexerStatus.record(limited, {:limit, DateTime.add(@now, 600)}, @now)
      failing = indexer!("fail.example")
      :written = IndexerStatus.record(failing, :timeout, @now)
      due = indexer!("due.example")
      :written = IndexerStatus.record(due, :timeout, DateTime.add(@now, -120))

      rows = Health.check_all()
      colour = &(row(rows, "indexer-#{&1.id}").status |> elem(0))

      assert Enum.map([flare, locked, limited, failing, due], colour) ==
               [:error, :error, :warning, :warning, :warning]
    end

    test "a definition that no longer loads is red; a held update stays yellow" do
      put_env(:indexer_source, Native)

      put_env(:indexer_adapters, %{
        newznab: Cinder.Acquisition.Indexer.Newznab,
        torznab: Cinder.Acquisition.Indexer.Torznab,
        cardigann: Cinder.Acquisition.Indexer.Cardigann
      })

      base = DefinitionFixtures.definition()
      DefinitionFixtures.mirror!(base)
      broken = DefinitionFixtures.cardigann!(base)
      :written = IndexerStatus.record(broken, :success, @now)

      :ok =
        Definitions.store_results([
          {DefinitionFixtures.blob_sha(base), {:error, :not_utf8}}
        ])

      assert row(Health.check_all(), "indexer-#{broken.id}").status ==
               {:error, {:native_indexer, {:definition_no_longer_loads, :not_utf8}, @now}}

      :ok = Cinder.Indexers.delete(nil, broken.id, broken.lock_version)
      second = DefinitionFixtures.definition("tracker", %{"name" => "Second"})
      DefinitionFixtures.mirror!(second)
      held = DefinitionFixtures.cardigann!(second, %{"password" => "hunter2"})
      :written = IndexerStatus.record(held, :success, @now)
      DefinitionFixtures.mirror!(DefinitionFixtures.failing("held"))

      assert row(Health.check_all(), "indexer-#{held.id}").status ==
               {:warning, {:native_indexer, {:definition_update_held, :fails, @now}, @now}}
    end

    # #1791: the row carries the entry's code beside the wait, and the status reads the wait.
    test "a held, never-checked indexer's row reads never checked and carries the held code" do
      put_env(:indexer_source, Native)

      put_env(:indexer_adapters, %{
        newznab: Cinder.Acquisition.Indexer.Newznab,
        cardigann: Cinder.Acquisition.Indexer.Cardigann
      })

      DefinitionFixtures.mirror!(DefinitionFixtures.definition())
      held = DefinitionFixtures.cardigann!(DefinitionFixtures.definition(), %{"password" => "x"})

      DefinitionFixtures.mirror!(
        DefinitionFixtures.definition("tracker", %{"description" => "https://new.invalid/"})
      )

      row = row(Health.check_all(), "indexer-#{held.id}")

      assert {row.status, row.indexer_state, row.definition_code} ==
               {{:warning, {:native_indexer, :never_checked, @now}}, :never_checked,
                {:held, :hosts}}
    end

    test "under Prowlarr or the mock, no per-indexer row" do
      indexer!("ok.example")
      assert ids_after_indexer(Health.check_all()) == ["indexer"]

      put_env(:indexer_source, Prowlarr)
      assert ids_after_indexer(Health.check_all()) == ["indexer"]
    end

    test "Health.check/1 reads Native's recorded state" do
      put_env(:indexer_source, Native)
      assert Health.check("indexer") == {:error, :no_indexer_added}
    end
  end

  describe "the stored-credentials row (#1657)" do
    setup do
      stub_check_all_services()
      :ok
    end

    test "counts configured indexers whose secrets do not decrypt, disabled ones included" do
      a = Cinder.NewznabFixtures.indexer!(:newznab, "a.example")
      b = Cinder.NewznabFixtures.indexer!(:newznab, "b.example")
      Cinder.NewznabFixtures.indexer!(:newznab, "ok.example")
      :ok = Cinder.NewznabFixtures.undecryptable!(a)
      :ok = Cinder.NewznabFixtures.undecryptable!(b)
      {:ok, _off} = Cinder.Indexers.set_enabled(nil, b.id, b.lock_version, false)

      assert row(Health.check_all(), "stored_credentials").status ==
               {:error, {:undecryptable_indexer_secrets, 2}}
    end

    test "with settings secrets and indexer secrets both failing, reports both counts" do
      a = Cinder.NewznabFixtures.indexer!(:newznab, "a.example")
      :ok = Cinder.NewznabFixtures.undecryptable!(a)
      Repo.insert!(%Cinder.Settings.Setting{key: "tmdb_token", value: "garbage", is_secret: true})

      assert row(Health.check_all(), "stored_credentials").status ==
               {:error, {:undecryptable_secrets, 1, 1}}
    end

    test "with every secret readable, no row" do
      Cinder.NewznabFixtures.indexer!(:newznab, "ok.example")
      refute row(Health.check_all(), "stored_credentials")
    end
  end
end
