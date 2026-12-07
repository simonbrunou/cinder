defmodule Cinder.HealthTest do
  use Cinder.DataCase, async: false

  import Mox
  import Cinder.ConfigCase, only: [put_env: 2, restore_env_on_exit: 1]

  alias Cinder.Health
  alias Cinder.Library.SidecarQuarantine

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

  describe "check/1" do
    test "a failure while resolving the adapter is an error status, never a raise" do
      stub(Cinder.Books.PrimaryMetadataMock, :provider, fn -> raise "boom" end)

      assert {:error, %RuntimeError{message: "boom"}} = Health.check("openlibrary")
    end

    test "a migration source outside the configured map is not configured" do
      put_env(:migration_sources, %{})

      assert Health.check("radarr") == {:error, :not_configured}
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

    test "an existing, unwritable library directory is unhealthy" do
      # mkdir_p on an existing directory always returns :ok even when the app cannot create
      # files or subdirectories in it (a read-only mount, a Docker UID/GID mismatch) — the
      # writability check must go further than that.
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
      stub(Cinder.Library.FilesystemMock, :write_exclusive, fn _, _ -> {:error, :eacces} end)
      stub(Cinder.Library.FilesystemMock, :rm, fn _ -> {:error, :enoent} end)
      assert Health.check("movies_library") == {:error, :eacces}
    end

    test "a probe name another file already holds is never removed" do
      stub(Cinder.Library.FilesystemMock, :mkdir_p, fn _ -> :ok end)
      expect(Cinder.Library.FilesystemMock, :write_exclusive, fn _, "" -> {:error, :eexist} end)
      expect(Cinder.Library.FilesystemMock, :rm, 0, fn _ -> :ok end)

      assert Health.check("movies_library") == {:error, :eexist}
    end
  end

  describe "check_all/0" do
    test "a download protocol with no client has no row" do
      stub_check_all_services()
      put_env(:download_clients, %{usenet: Cinder.Download.SabnzbdClientMock})

      rows = Health.check_all()

      refute row(rows, "torrent")
      assert row(rows, "usenet").status == :ok
    end

    test "turns an exiting impl into an error row instead of crashing the task" do
      stub_check_all_services()
      stub(Cinder.Acquisition.IndexerMock, :health, fn -> exit(:boom) end)

      assert {:error, {:exit, :boom}} = row(Health.check_all(), "indexer").status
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
    alias Cinder.Acquisition.IndexerSource.Native
    alias Cinder.DefinitionFixtures

    @now ~U[2026-11-26 12:00:00Z]

    setup do
      put_env(Native, clock: fn -> @now end)
      stub_check_all_services()
      # The Prowlarr source's own probe, for the cases that select it.
      Req.Test.stub(Cinder.ProwlarrStub, &Plug.Conn.send_resp(&1, 200, "[]"))
      :ok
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
