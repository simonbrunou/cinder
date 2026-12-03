defmodule Cinder.Acquisition.Indexer.NewznabRetryTest do
  # #1759: a Newznab or Torznab first answer with a retry status (502, 503, 504, 408) whose body
  # `Cinder.Acquisition.Indexer.NewznabAnswer` classes as rejected credentials or a limit is the
  # answer, with no retry; every other first answer with a retry status keeps its one retry,
  # under the deadline and budget of `request/3`'s doc (`Cinder.Acquisition.IndexerRetryTest`).
  # Each path the adapters send through
  # `Cinder.Acquisition.Indexer.request/3` is checked: a search request, the caps fetch, and the
  # Test's caps refetch and search. Each stub answers the first request of the kind under test
  # (caps, or any other `t`) with the answer under test, and every other request with a success,
  # so a retry shows as a second request of that kind and as the success it answers.
  #
  # Not async: Native's clock is Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.NewznabFixtures

  alias Cinder.Acquisition.Indexer.{Newznab, NewznabAnswer, Torznab}
  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.ConfigCase
  alias Cinder.Indexers

  @now ~U[2026-11-26 12:00:00Z]

  @adapters [{Newznab, :newznab}, {Torznab, :torznab}]

  @credentials error(100, "Incorrect user credentials")
  @limit error(500, "Request limit reached")

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp context, do: %{deadline_at: System.monotonic_time(:millisecond) + 90_000}

  defp status(indexer), do: IndexerStatus.read([indexer])[indexer.id]

  defp outcome(indexer, {:ok, _rows, %Report{indexers: indexers}}),
    do: indexers[{"native", indexer.id}].outcome

  defp outcome(indexer, {:error, {:no_indexer_answered, %Report{indexers: indexers}}}),
    do: indexers[{"native", indexer.id}].outcome

  # Answers the first request of kind `kind` (`"caps"` or `"search"`, any `t` but caps) with
  # `first`, and every other request with the default caps or an empty RSS page.
  defp first_answer(host, kind, first) do
    sent = start_supervised!({Agent, fn -> false end}, id: make_ref())

    route(%{
      host => fn conn, query ->
        request_kind = if query["t"] == "caps", do: "caps", else: "search"

        if request_kind == kind and not Agent.get_and_update(sent, &{&1, true}),
          do: respond(conn, first),
          else: :default
      end
    })
  end

  # Every request the stub got for `host` so far, caps included, as its `t`, in order.
  defp requests(host) do
    receive do
      {:newznab_request, ^host, query} -> [query["t"] | requests(host)]
    after
      0 -> []
    end
  end

  defp delete!(indexer), do: :ok = Indexers.delete(nil, indexer.id, indexer.lock_version)

  # What the status row holds of a final answer: the rejected credentials, or the limit's end.
  defp recorded(%{credentials_rejected: true}), do: :rejected_credentials
  defp recorded(%{backoff: :limit, backoff_until: until}), do: {:limit, until}
  defp recorded(status), do: status

  # The Test's final first answers: the body, the Test's outcome and what the status row holds.
  @test_finals [
    {error(100, "Incorrect user credentials"), :rejected_credentials, :rejected_credentials},
    {error(500, "Request limit reached"), :limit, {:limit, ~U[2026-11-26 13:00:00Z]}}
  ]

  describe "a search request" do
    test "answered 503 with a credentials <error> is sent once and rejects the credentials" do
      for {_adapter, type} <- @adapters do
        indexer = indexer!(type, "#{type}.example")
        first_answer("#{type}.example", "search", {503, @credentials})

        answer = Native.search("tt0133093")

        assert {type, requests("#{type}.example")} == {type, ["caps", "movie"]}
        assert {type, outcome(indexer, answer)} == {type, {:failed, :rejected_credentials}}

        assert %{credentials_rejected: true, credentials_rejected_by: :code} = status(indexer)
        assert status(indexer).credentials_rejected_code == 100

        delete!(indexer)
      end
    end

    test "answered 502, 503, 504 or 408 with a limit <error> is sent once and starts a limit" do
      for {_adapter, type} <- @adapters, status <- [502, 503, 504, 408] do
        indexer = indexer!(type, "#{type}-#{status}.example")
        first_answer("#{type}-#{status}.example", "search", {status, @limit})

        answer = Native.search("tt0133093")

        assert {type, status, requests("#{type}-#{status}.example")} ==
                 {type, status, ["caps", "movie"]}

        assert {type, status, outcome(indexer, answer)} ==
                 {type, status, {:failed, {:limit, ~U[2026-11-26 13:00:00Z]}}}

        assert {type, status, status(indexer).backoff, status(indexer).backoff_until} ==
                 {type, status, :limit, ~U[2026-11-26 13:00:00Z]}

        delete!(indexer)
      end
    end

    # The limit ends at `NewznabAnswer.limit_until/2` of its wait: a Retry-After it reads, else
    # the description's "Retry in N minutes", else 1 h (the case above).
    test "a 503 limit ends at its Retry-After, else at its Retry in N minutes" do
      retry_in = error(501, "Request limit reached. Retry in 7 minutes.")

      for {name, answer, until} <- [
            {"Retry-After", {503, [{"retry-after", "120"}], @limit}, ~U[2026-11-26 12:02:00Z]},
            {"Retry in", {503, [], retry_in}, ~U[2026-11-26 12:07:00Z]},
            {"both", {503, [{"retry-after", "120"}], retry_in}, ~U[2026-11-26 12:02:00Z]},
            {"an unread Retry-After", {503, [{"retry-after", "soon"}], retry_in},
             ~U[2026-11-26 12:07:00Z]}
          ] do
        indexer = indexer!(:newznab, "a.example")
        first_answer("a.example", "search", answer)

        result = Native.search("tt0133093")

        assert {name, requests("a.example")} == {name, ["caps", "movie"]}
        assert {name, outcome(indexer, result)} == {name, {:failed, {:limit, until}}}
        assert {name, status(indexer).backoff_until} == {name, until}

        delete!(indexer)
      end
    end

    test "answered 503 with another <error> or with no <error> answer gets its one retry" do
      for {_adapter, type} <- @adapters,
          {name, body} <- [
            {"code 900", error(900, "Unknown error")},
            {"code 201", error(201, "Incorrect parameter")},
            {"code 500 without limit", error(500, "Internal error")},
            {"code 101 below the root", "<rss><error code=\"101\" description=\"x\"/></rss>"},
            {"down", "down"},
            {"empty", ""}
          ] do
        indexer = indexer!(type, "#{type}.example")
        first_answer("#{type}.example", "search", {503, body})

        answer = Native.search("tt0133093")

        assert {type, name, requests("#{type}.example")} ==
                 {type, name, ["caps", "movie", "movie"]}

        assert {type, name, outcome(indexer, answer)} == {type, name, :asked}

        delete!(indexer)
      end
    end
  end

  describe "a caps fetch" do
    test "answered 503 with a credentials or a limit <error> is sent once" do
      for {adapter, type} <- @adapters,
          {body, reason} <- [
            {@credentials, :rejected_credentials},
            {@limit, {:limit, ~U[2026-11-26 13:00:00Z]}}
          ] do
        indexer = indexer!(type, "#{type}.example")
        first_answer("#{type}.example", "caps", {503, body})

        assert {type, reason, adapter.search(indexer, {:search, "tt0133093"}, context())} ==
                 {type, reason, {[], {:failed, reason}}}

        assert {type, reason, requests("#{type}.example")} == {type, reason, ["caps"]}
        assert {type, reason, recorded(status(indexer))} == {type, reason, reason}

        delete!(indexer)
      end
    end

    test "answered 503 with no <error> answer gets its one retry" do
      for {adapter, type} <- @adapters do
        indexer = indexer!(type, "#{type}.example")
        first_answer("#{type}.example", "caps", {503, "down"})

        assert {[], :asked} = adapter.search(indexer, {:search, "tt0133093"}, context())
        assert {type, requests("#{type}.example")} == {type, ["caps", "caps", "movie"]}

        delete!(indexer)
      end
    end
  end

  describe "the Test" do
    test "a caps refetch answered 503 with a credentials or a limit <error> is sent once" do
      for {_adapter, type} <- @adapters, {body, outcome, recorded} <- @test_finals do
        indexer = indexer!(type, "#{type}.example")
        first_answer("#{type}.example", "caps", {503, body})

        assert {type, outcome, Native.test_indexer(indexer.id)} ==
                 {type, outcome, {:ok, %{outcome: outcome, at: @now}}}

        assert {type, outcome, requests("#{type}.example")} == {type, outcome, ["caps"]}
        assert {type, outcome, recorded(status(indexer))} == {type, outcome, recorded}

        delete!(indexer)
      end
    end

    test "a search answered 503 with a credentials or a limit <error> is sent once, after caps" do
      for {_adapter, type} <- @adapters, {body, outcome, recorded} <- @test_finals do
        indexer = indexer!(type, "#{type}.example")
        first_answer("#{type}.example", "search", {503, body})

        assert {type, outcome, Native.test_indexer(indexer.id)} ==
                 {type, outcome, {:ok, %{outcome: outcome, at: @now}}}

        assert {type, outcome, requests("#{type}.example")} ==
                 {type, outcome, ["caps", "search"]}

        assert {type, outcome, recorded(status(indexer))} == {type, outcome, recorded}

        delete!(indexer)
      end
    end

    test "a search answered 503 with no <error> answer gets its one retry" do
      for {_adapter, type} <- @adapters do
        indexer = indexer!(type, "#{type}.example")
        first_answer("#{type}.example", "search", {503, "down"})

        assert {:ok, %{outcome: :success}} = Native.test_indexer(indexer.id)
        assert {type, requests("#{type}.example")} == {type, ["caps", "search", "search"]}

        delete!(indexer)
      end
    end
  end

  describe "NewznabAnswer.final?/2" do
    test "on each retry status, is true for a credentials or a limit <error>, false for the rest" do
      final = [
        error(100, "Incorrect user credentials"),
        error(101, "Account suspended"),
        error(102, "Insufficient privileges"),
        error(910, "API disabled"),
        error(500, "Request limit reached"),
        error(501, "Daily LIMIT reached")
      ]

      retried = [
        error(500, "Internal error"),
        error(501, "Not implemented"),
        error(900, "Unknown error"),
        error(201, "Incorrect parameter"),
        error(300, "No such item"),
        "<rss><error code=\"100\" description=\"x\"/></rss>",
        "<html><body>Service Unavailable</body></html>",
        "down",
        ""
      ]

      for status <- [502, 503, 504, 408] do
        for body <- final do
          response = Req.Response.new(status: status, body: body)
          assert {status, body, NewznabAnswer.final?(response, @now)} == {status, body, true}
        end

        for body <- retried do
          response = Req.Response.new(status: status, body: body)
          assert {status, body, NewznabAnswer.final?(response, @now)} == {status, body, false}
        end
      end
    end
  end
end
