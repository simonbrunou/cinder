defmodule Cinder.Acquisition.Indexer.NewznabRetryTest do
  # #1759: a Newznab or Torznab first answer with a retry status (502, 503, 504, 408) whose body
  # `Cinder.Acquisition.Indexer.NewznabAnswer` classes as rejected credentials or a limit is the
  # answer, with no retry; every other first answer with a retry status keeps its one retry,
  # under the deadline and budget of `request/3`'s doc (`Cinder.Acquisition.IndexerRetryTest`).
  # The path checked is the Test's caps refetch, which the adapters send through
  # `Cinder.Acquisition.Indexer.request/3`. Each stub answers the first request of the kind under
  # test (caps, or any other `t`) with the answer under test, and every other request with a
  # success, so a retry shows as a second request of that kind and as the success it answers.
  #
  # Not async: Native's clock is Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.NewznabFixtures

  alias Cinder.Acquisition.Indexer.{Newznab, Torznab}
  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.ConfigCase
  alias Cinder.Indexers

  @now ~U[2026-11-26 12:00:00Z]

  @adapters [{Newznab, :newznab}, {Torznab, :torznab}]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp status(indexer), do: IndexerStatus.read([indexer])[indexer.id]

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
  end
end
