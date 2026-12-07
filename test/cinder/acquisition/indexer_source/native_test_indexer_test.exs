defmodule Cinder.Acquisition.IndexerSource.NativeTestIndexerTest do
  # The per-indexer Test (`Native.test_indexer/1`, #1657, #1619 point 11, #1625 point 3) through
  # the real Newznab and Torznab adapters behind the `Cinder.NewznabStub` plug
  # (`Cinder.NewznabFixtures.route/1`), whose stub tells the test process of every request, so a
  # refused Test shows as a request that never came. A blocking stub `receive`s and never sleeps.
  # Every expected time is a literal.
  #
  # Not async: Native's clock and budget, the adapter map and the lease are global config.
  use Cinder.DataCase, async: false

  import Cinder.NewznabFixtures

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.{IndexerStatus, Lease}
  alias Cinder.ConfigCase
  alias Cinder.Indexers
  alias Cinder.Repo

  @now ~U[2026-11-26 12:00:00Z]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp at(seconds), do: DateTime.add(@now, seconds, :second)
  defp status(indexer), do: IndexerStatus.read([indexer])[indexer.id]

  # Every request the stub got for `host` so far, caps included, in order.
  defp requests(host) do
    receive_requests([])
    |> Enum.filter(fn {request_host, _query} -> request_host == host end)
    |> Enum.map(&elem(&1, 1))
  end

  defp receive_requests(acc) do
    receive do
      {:newznab_request, host, query} -> receive_requests([{host, query} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Answers the Test's `t=search` with `answer`, every caps request with the default caps.
  defp search_route(answer) do
    fn conn, query ->
      case query do
        %{"t" => "search"} -> respond(conn, answer)
        _caps -> :default
      end
    end
  end

  describe "a passing Test" do
    test "with caps that list no category under the type's, sends no cat" do
      indexer = indexer!(:newznab, "nzb.example")

      route(%{
        "nzb.example" => fn conn, query ->
          case query do
            %{"t" => "caps"} -> respond(conn, caps(categories: [7020]))
            %{"t" => "search"} -> respond(conn, rss())
          end
        end
      })

      assert {:ok, %{outcome: :success}} = Native.test_indexer(indexer.id)
      assert [_caps, search] = requests("nzb.example")
      refute Map.has_key?(search, "cat")
    end
  end

  describe "a failing Test" do
    test "a stub that never answers ends the Test as a timeout failure at its budget" do
      ConfigCase.put_env(Native, clock: fn -> @now end, test_budget_ms: 500)
      indexer = indexer!(:newznab, "slow.example")

      route(%{
        "slow.example" => fn _conn, _query ->
          receive do
            :never_sent -> :default
          end
        end
      })

      assert Native.test_indexer(indexer.id) == {:ok, %{outcome: :timeout, at: @now}}
      assert %{level: 1, last_failure: :timeout} = status(indexer)
    end
  end

  describe "a refused Test sends no request" do
    test "for an indexer whose secrets do not decrypt" do
      indexer = indexer!(:newznab, "locked.example")
      :ok = undecryptable!(indexer)
      route(%{"locked.example" => search_route(rss())})

      assert Native.test_indexer(indexer.id) == {:error, :undecryptable_secrets}
      refute_received {:newznab_request, "locked.example", _query}
      assert Repo.get(IndexerStatus, indexer.id) == nil
    end
  end

  describe "an edit while the Test runs" do
    test "a config_version rise leaves the status row and the last Test unchanged" do
      indexer = indexer!(:newznab, "nzb.example")
      {:written, before} = IndexerStatus.record_test(indexer, {:http_status, 503}, at(-60))
      before_status = status(indexer)

      route(%{
        "nzb.example" => fn conn, query ->
          case query do
            %{"t" => "search"} ->
              {:ok, _edited} =
                Indexers.update(nil, indexer.id, indexer.lock_version, %{api_path: "/v2/api"})

              respond(conn, rss())

            _caps ->
              :default
          end
        end
      })

      assert Native.test_indexer(indexer.id) == {:error, :dropped}

      edited = Repo.get!(Cinder.Indexers.ConfiguredIndexer, indexer.id)
      assert edited.config_version == indexer.config_version + 1
      stored = Repo.get!(IndexerStatus, indexer.id)
      assert IndexerStatus.last_test(stored) == before
      assert Map.delete(stored, :__meta__) == Map.delete(before_status, :__meta__)
    end
  end

  describe "the slot" do
    # Holds `indexer`'s slot in a supervised task until it gets `:finish`.
    defp hold_slot(indexer) do
      test_pid = self()

      holder =
        start_supervised!(
          {Task,
           fn ->
             Lease.run(
               indexer.id,
               [deadline_at: System.monotonic_time(:millisecond) + 60_000],
               fn ->
                 send(test_pid, :holding)

                 receive do
                   :finish -> :ok
                 end
               end
             )
           end}
        )

      assert_receive :holding
      holder
    end

    test "a Test still waiting for the slot at its budget sends nothing and records nothing" do
      ConfigCase.put_env(Native, clock: fn -> @now end, test_budget_ms: 300)
      indexer = indexer!(:newznab, "nzb.example")
      route(%{"nzb.example" => search_route(rss())})
      holder = hold_slot(indexer)

      assert Native.test_indexer(indexer.id) == {:error, :deadline}
      refute_received {:newznab_request, "nzb.example", _query}
      assert Repo.get(IndexerStatus, indexer.id) == nil

      # The control: once the slot frees, the same Test reaches the stub and records.
      send(holder, :finish)
      ConfigCase.put_env(Native, clock: fn -> @now end, test_budget_ms: 10_000)
      assert {:ok, %{outcome: :success}} = Native.test_indexer(indexer.id)
      assert [%{"t" => "caps"}, %{"t" => "search"}] = requests("nzb.example")
    end
  end
end
