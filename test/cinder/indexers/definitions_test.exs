defmodule Cinder.Indexers.DefinitionsTest do
  # One test attaches a global telemetry handler on the repo's queries.
  use Cinder.DataCase, async: false

  alias Cinder.Indexers.Definitions
  alias Cinder.Indexers.Definitions.{Copy, Entry, Loader, LoadResult, Set, StoredSet, UpdateRun}
  alias Cinder.Indexers.Definitions.Set.{DefinitionFile, Versions}

  @commit_a String.duplicate("a", 40)
  @commit_b String.duplicate("b", 40)
  @commit_c String.duplicate("c", 40)
  @success ~U[2026-11-20 08:00:00Z]

  # A definition written for Cinder's tests, as LoadCheckTest's @base, with its own id.
  defp yaml(id, extra \\ %{}) do
    %{
      "id" => id,
      "name" => "Cinder Test #{id}",
      "description" => "Written for Cinder's tests: #{id}",
      "language" => "en-US",
      "type" => "public",
      "encoding" => "UTF-8",
      "links" => ["https://tracker.invalid/"],
      "settings" => [],
      "caps" => %{"modes" => %{"search" => ["q"]}},
      "search" => %{
        "rows" => %{"selector" => "tr"},
        "fields" => %{"title" => %{"selector" => "a"}}
      }
    }
    |> Map.merge(extra)
    |> Jason.encode!()
  end

  defp blob_sha(bytes),
    do: :crypto.hash(:sha, "blob #{byte_size(bytes)}\0" <> bytes) |> Base.encode16(case: :lower)

  defp file(folder, name, bytes),
    do: %DefinitionFile{folder: folder, name: name, blob_sha: blob_sha(bytes), bytes: bytes}

  # A file whose bytes depend only on its name, so the same name in two folders shares a blob.
  defp file(folder, name), do: file(folder, name, yaml(Path.rootname(name)))

  defp answer(commit, files, opts \\ []) do
    min = Keyword.get(opts, :min, 11)
    max = Keyword.get(opts, :max, 12)

    %Set{
      commit: commit,
      versions: %Versions{
        min: min,
        max: max,
        values: %{"MIN_VERSION" => "#{min}", "MAX_VERSION" => "#{max}"}
      },
      files: files
    }
  end

  # `count` distinct v11 names, `prefix-1.yml` and up.
  defp names(count, prefix \\ "n"),
    do: for(i <- 1..count//1, do: file("v11", "#{prefix}-#{i}.yml"))

  defp in_folder(folder, files), do: Enum.map(files, &%{&1 | folder: folder})

  # The pure loader, reporting each call to the test: no worker, so the big sets stay fast.
  defp counting_check do
    test_pid = self()

    fn bytes ->
      send(test_pid, {:checked, bytes})
      Loader.load(bytes)
    end
  end

  defp apply_counting(set), do: Definitions.apply_set(set, check: counting_check())

  defp checked do
    receive do
      {:checked, bytes} -> [bytes | checked()]
    after
      0 -> []
    end
  end

  defp entry(name), do: Repo.get_by!(Entry, name: name)

  describe "apply_set/2: the 100-name floor and the 90% line" do
    test "a first answer of 100 names loads and one of 99 is refused" do
      assert {:error, {:first_too_small, %{commit: @commit_a, count: 99}}} =
               apply_counting(answer(@commit_a, names(99)))

      assert Definitions.set_state() ==
               {:first_too_small,
                %{commit: @commit_a, count: 99, loaded: nil, failing_since: nil, error: nil}}

      assert Definitions.name_status("n-1.yml") == :never_loaded

      assert Repo.aggregate(Entry, :count) == 0
      assert checked() == []

      assert {:ok, {:loaded, %{count: 100, commit: @commit_b}}} =
               apply_counting(answer(@commit_b, names(100)))

      assert Repo.aggregate(Entry, :count) == 100
    end

    test "the count stops at the engine's version, never at MAX_VERSION" do
      above = answer(@commit_a, in_folder("v13", names(100)), max: 13)
      assert {:error, {:first_too_small, %{count: 0}}} = apply_counting(above)

      below = answer(@commit_b, in_folder("v12", names(100)), max: 11)
      assert {:ok, {:loaded, %{count: 100, commit: @commit_b}}} = apply_counting(below)
    end
  end

  describe "accept_smaller_set/1" do
    test "takes only the commit of the refusal the set state holds" do
      assert {:error, :not_refused} = Definitions.accept_smaller_set(@commit_a)

      assert {:error, {:first_too_small, _}} = apply_counting(answer(@commit_a, names(99)))
      assert {:error, :not_refused} = Definitions.accept_smaller_set(@commit_b)
      assert Repo.get!(StoredSet, 1).accepted_commit == nil

      {:ok, _state} = apply_counting(answer(@commit_c, names(100)))
      assert {:error, :not_refused} = Definitions.accept_smaller_set(@commit_c)

      assert {:error, {:cinder_too_old, _}} =
               apply_counting(answer(@commit_b, names(100), min: 13))

      assert {:error, :not_refused} = Definitions.accept_smaller_set(@commit_b)
    end
  end

  describe "apply_set/2: folders" do
    test "a folder spelled with a leading zero or past six digits is not read" do
      odd = [
        file("v011", "n-1.yml", yaml("zero")),
        file("v0012", "zero.yml"),
        file("v1000000", "huge.yml")
      ]

      {:ok, {:loaded, %{count: 100}}} = apply_counting(answer(@commit_a, names(100) ++ odd))

      assert %{folder: 11, newer_folder: nil} = entry("n-1.yml")
      assert Definitions.name_status("zero.yml") == :removed_upstream
      assert Definitions.name_status("huge.yml") == :removed_upstream
    end
  end

  describe "apply_set/2: load checks" do
    test "run once per blob hash, never inside the transaction, and none on a second apply" do
      test_pid = self()
      handler = "definitions-test-#{inspect(self())}"

      :telemetry.attach(
        handler,
        [:cinder, :repo, :query],
        fn _event, _measures, %{query: query}, _config -> send(test_pid, {:query, query}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      # n-1.yml is the same bytes in v11 and v12; a.yml and b.yml share one blob in v11.
      shared = yaml("shared")

      files =
        names(100) ++
          [file("v12", "n-1.yml"), file("v11", "a.yml", shared), file("v11", "b.yml", shared)]

      {:ok, _state} = apply_counting(answer(@commit_a, files))

      events = collect_events()
      checks = Enum.filter(events, &match?({:checked, _}, &1))
      assert length(checks) == 101
      assert length(Enum.uniq(checks)) == 101

      first_write = Enum.find_index(events, &transaction_start?/1)
      last_check = events |> Enum.with_index() |> Enum.filter(&match?({{:checked, _}, _}, &1))
      assert first_write
      assert Enum.all?(last_check, fn {_check, index} -> index < first_write end)

      {:ok, _state} = apply_counting(answer(@commit_b, files))
      assert checked() == []
    end

    test "a check past its timeout has no answer; the timeout is 5 minutes" do
      assert Definitions.check_timeout_ms() == 300_000

      hung = yaml("hung")

      check = fn
        ^hung ->
          receive do
            :never -> :ok
          end

        bytes ->
          Loader.load(bytes)
      end

      # Only the hung check runs under the shrunk deadline; the one meant to finish gets 10 s of
      # headroom for a loaded host (testing.md, #1118).
      {answers, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Definitions.check_copies([%{blob_sha: "hung", bytes: hung}],
            check: check,
            timeout_ms: 500
          )
        end)

      assert answers == []
      assert log =~ "indexer definition load check timed out: blob hung"

      assert [{"ok", {:ok, _definition}}] =
               Definitions.check_copies([%{blob_sha: "ok", bytes: yaml("ok")}],
                 check: check,
                 timeout_ms: 10_000
               )
    end

    test "a check that raises stores no result for its blob, and the rest applies" do
      broken = yaml("broken")

      check = fn
        ^broken -> raise "boom at https://tracker.invalid/"
        bytes -> Loader.load(bytes)
      end

      files = names(100) ++ [file("v11", "broken.yml", broken)]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, {:loaded, %{count: 101}}} =
                   Definitions.apply_set(answer(@commit_a, files), check: check)
        end)

      assert log =~ "indexer definition load check raised on blob"
      assert log =~ "RuntimeError"
      refute log =~ "https"
      assert %{result: :unchecked} = Enum.find(Definitions.picker(), &(&1.name == "broken.yml"))
      assert [%{blob_sha: sha}] = Definitions.stale_copies()
      assert sha == blob_sha(broken)
    end

    test "the default check is LoadCheck's, selector codes included" do
      # A comment in a selector is a code of the selector gate, which Loader.load/1 never adds.
      odd =
        yaml("odd", %{
          "search" => %{
            "rows" => %{"selector" => "tr /* x */"},
            "fields" => %{"title" => %{"selector" => "a"}}
          }
        })

      # Three files: the first answer is refused before any check, and accepted.
      files = names(2, "d") ++ [file("v11", "odd.yml", odd)]
      assert {:error, {:first_too_small, _}} = Definitions.apply_set(answer(@commit_a, files))
      :ok = Definitions.accept_smaller_set(@commit_a)
      assert {:ok, _state} = Definitions.apply_set(answer(@commit_a, files))

      assert %{result: {:not_supported, codes}} =
               Enum.find(Definitions.picker(), &(&1.name == "odd.yml"))

      assert {:selector, :comment} in codes
    end
  end

  defp collect_events do
    receive do
      {:checked, _bytes} = event -> [event | collect_events()]
      {:query, _query} = event -> [event | collect_events()]
    after
      0 -> []
    end
  end

  defp transaction_start?({:query, query}),
    do: query |> String.downcase() |> String.starts_with?(["begin", "savepoint"])

  defp transaction_start?(_event), do: false

  describe "deleting what nothing uses" do
    test "the next apply deletes the copies and results no entry uses and keeps the rest" do
      {:ok, _state} = apply_counting(answer(@commit_a, names(100) ++ [file("v11", "old.yml")]))
      old = entry("old.yml").blob_sha
      kept = entry("n-1.yml").blob_sha

      %{schema_version: version, revision: revision} = Loader.fingerprint()

      # Results an older and a newer build wrote, on either side of the current one.
      for other <- [revision - 1, revision + 1] do
        Repo.insert!(%LoadResult{
          blob_sha: kept,
          schema_version: version,
          revision: other,
          outcome: :loads,
          replaces: ["ghost"]
        })
      end

      {:ok, _state} = apply_counting(answer(@commit_b, names(100)))

      # The entry's replaces come from the current result, never another fingerprint's.
      assert entry("n-1.yml").replaces == []
      assert Definitions.name_status("ghost.yml") == :removed_upstream

      refute Repo.exists?(from(c in Copy, where: c.blob_sha == ^old))
      refute Repo.exists?(from(r in LoadResult, where: r.blob_sha == ^old))
      assert Repo.exists?(from(c in Copy, where: c.blob_sha == ^kept))

      assert [%{revision: ^revision}] =
               Repo.all(from(r in LoadResult, where: r.blob_sha == ^kept))

      assert Repo.aggregate(Copy, :count) == 100
      assert Repo.aggregate(LoadResult, :count) == 100
    end
  end

  describe "set_state/1" do
    test "never loaded before the first apply; loaded with count, commit and time after it" do
      assert Definitions.set_state() == {:never_loaded, %{error: nil}}

      before = DateTime.utc_now(:second)
      {:ok, _state} = apply_counting(answer(@commit_a, names(100)))
      after_apply = DateTime.utc_now(:second)

      assert {:loaded, %{count: 100, commit: @commit_a, loaded_at: loaded_at}} =
               Definitions.set_state()

      assert DateTime.compare(loaded_at, before) != :lt
      assert DateTime.compare(loaded_at, after_apply) != :gt

      assert Repo.get!(StoredSet, 1).versions == %{"MIN_VERSION" => "11", "MAX_VERSION" => "12"}
    end

    # The update job's run row (`Cinder.Indexers.Definitions.Updater`), written as a run would.
    defp run_row!(fields) do
      Repo.insert!(
        struct(
          UpdateRun,
          [id: 1, started_at: @success, ended_at: @success, outcome: :failed] ++ fields
        )
      )
    end

    test "never loaded carries the last run's error tag, nil after a success or no run" do
      assert Definitions.set_state() == {:never_loaded, %{error: nil}}
      run_row!(error: :erlang.term_to_binary(:no_master_ref))
      assert Definitions.set_state() == {:never_loaded, %{error: :no_master_ref}}

      Repo.update_all(UpdateRun, set: [outcome: :unchanged, error: nil])
      assert Definitions.set_state() == {:never_loaded, %{error: nil}}
    end
  end
end
