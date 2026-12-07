defmodule Cinder.Acquisition.IndexerSource.Native.IndexerStatusTest do
  # Native's backoff state (#1654): the transitions an answer makes (#1619 points 1, 3 and 11,
  # #1636 point 2), which answers write the row, and a dropped pool checkout. Every expected time
  # is a literal.
  use Cinder.DataCase, async: true

  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.Indexers
  alias Cinder.Repo
  alias Cinder.Test.HeldPool

  @now ~U[2026-11-26 12:00:00Z]

  defp fresh, do: IndexerStatus.new(1)

  defp at(seconds), do: DateTime.add(@now, seconds, :second)

  # Folds `answers` over a fresh status, each answered at `@now`.
  defp after_answers(answers, status \\ fresh()),
    do: Enum.reduce(answers, status, &IndexerStatus.transition(&2, &1, @now))

  defp indexer!(overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          name: "Indexer #{System.unique_integer([:positive])}",
          type: :newznab,
          base_url: "https://indexer.example",
          api_path: "/api"
        },
        overrides
      )

    {:ok, row} = Indexers.create(nil, attrs, %{"api_key" => "nzb-key-0123456789"})
    row
  end

  describe "a dropped pool checkout" do
    # Once this process switches to `Cinder.Test.HeldPool`'s pool, the pool drops the checkout of
    # its first status read, which raises `DBConnection.ConnectionError`.
    test "answers :not_written and logs the indexer id and the error's module only" do
      indexer = indexer!()
      held = HeldPool.start!()
      Repo.put_dynamic_repo(held)

      {result, log} =
        ExUnit.CaptureLog.with_log(fn -> IndexerStatus.record(indexer, :crashed, @now) end)

      Repo.put_dynamic_repo(Repo)

      assert result == :not_written

      # The warning's line ends at the module, and the log goes on, if at all, with an entry that
      # starts with its time (the `$time` of `config/config.exs`'s Logger format), not with more
      # of the warning. No entry holds the pool's name or the words "connection not available"
      # or "dropped from queue", which open the pool's message.
      line =
        "[warning] native indexer status of indexer #{indexer.id} not recorded: " <>
          "DBConnection.ConnectionError\n"

      assert [_before, rest] = String.split(log, line, parts: 2)
      assert rest == "" or rest =~ ~r/\A\d{2}:\d{2}:\d{2}\.\d{3} /
      refute log =~ Atom.to_string(held)
      refute log =~ "connection not available"
      refute log =~ "dropped from queue"

      assert Repo.get(IndexerStatus, indexer.id) == nil
    end
  end

  describe "a failure" do
    test "during a running limit backoff keeps the limit and its end, and climbs the level" do
      limited = after_answers([{:limit, at(7_200)}])
      status = IndexerStatus.transition(limited, :timeout, @now)

      assert {status.backoff, status.backoff_until, status.level, status.failures_in_row} ==
               {:limit, ~U[2026-11-26 14:00:00Z], 1, 1}

      # A failure whose step would end after the limit still keeps the limit and its end, so a
      # success, a passing Test and a config_version rise all leave it running.
      climbing = after_answers([:timeout, {:limit, at(60)}])
      status = IndexerStatus.transition(climbing, :timeout, @now)

      assert {status.backoff, status.backoff_until, status.level} ==
               {:limit, ~U[2026-11-26 12:01:00Z], 2}

      for answer <- [:success, :test_success] do
        after_success = IndexerStatus.transition(status, answer, at(30))

        assert {answer, after_success.backoff, after_success.backoff_until} ==
                 {answer, :limit, ~U[2026-11-26 12:01:00Z]}
      end

      reset = IndexerStatus.reset(status, 2)
      assert {reset.backoff, reset.backoff_until} == {:limit, ~U[2026-11-26 12:01:00Z]}

      # Once the limit has ended, a failure starts a failure backoff.
      ended = after_answers([{:limit, at(60)}])
      status = IndexerStatus.transition(ended, {:http_status, 503}, at(60))
      assert {status.backoff, status.backoff_until} == {:failure, ~U[2026-11-26 12:02:00Z]}
    end
  end

  describe "a success" do
    test "from a search leaves rejected credentials, which only a passing Test ends" do
      rejected = after_answers([{:rejected_credentials, {:code, 101}}])
      status = IndexerStatus.transition(rejected, :success, @now)

      assert {status.credentials_rejected, status.credentials_rejected_by,
              status.credentials_rejected_code} == {true, :code, 101}

      status = IndexerStatus.transition(rejected, :test_success, @now)

      assert {status.credentials_rejected, status.credentials_rejected_by,
              status.credentials_rejected_code} == {false, nil, nil}
    end
  end

  describe "rejected credentials" do
    test "mark the answer that rejected them, with no until-time" do
      for by <- [{:code, 100}, {:code, 101}, {:code, 102}, {:code, 910}, {:http_status, 401}] do
        status = after_answers([{:rejected_credentials, by}])
        {kind, code} = by

        assert {by, status.credentials_rejected, status.credentials_rejected_by,
                status.credentials_rejected_code, status.backoff, status.backoff_until} ==
                 {by, true, kind, code, :none, nil}

        assert {status.last_failure, status.last_failure_at} == {:rejected_credentials, @now}
      end
    end

    test "a refused Cardigann login marks its method, which only a passing Test ends (#1680)" do
      for {method, by} <- [
            post: :login_post,
            get: :login_get,
            form: :login_form,
            cookie: :login_cookie
          ] do
        status = after_answers([{:rejected_credentials, {:login_rejected, method}}, :success])

        assert {method, status.credentials_rejected, status.credentials_rejected_by,
                status.credentials_rejected_code, status.backoff, status.last_failure} ==
                 {method, true, by, nil, :none, :rejected_credentials}

        assert IndexerStatus.gate(status, @now) == {:failed, :rejected_credentials}

        status = IndexerStatus.transition(status, :test_success, @now)
        assert {method, status.credentials_rejected} == {method, false}
      end
    end

    test "a refused Cardigann login stores its method's kind as the last Test (#1680)" do
      indexer = indexer!()

      for {method, outcome} <- [
            post: :login_rejected,
            get: :login_rejected,
            form: :login_rejected,
            cookie: :cookie_rejected
          ] do
        answer = {:rejected_credentials, {:login_rejected, method}}

        assert {method, IndexerStatus.record_test(indexer, answer, @now)} ==
                 {method, {:written, %{outcome: outcome, at: @now}}}

        assert IndexerStatus.last_test(Repo.get(IndexerStatus, indexer.id)) ==
                 %{outcome: outcome, at: @now}
      end
    end
  end

  describe "other answers" do
    test "a rejection with no code and a grab's :indexer_auth_failed reject the credentials" do
      for answer <- [:rejected_credentials, :indexer_auth_failed] do
        status = after_answers([{:limit, at(600)}, answer])

        assert {answer, status.credentials_rejected, status.credentials_rejected_by,
                status.credentials_rejected_code} == {answer, true, nil, nil}

        assert {answer, status.backoff, status.backoff_until} ==
                 {answer, :limit, ~U[2026-11-26 12:10:00Z]}
      end
    end

    test "an answer outside the closed set raises" do
      assert_raise ArgumentError, fn -> after_answers([:not_an_answer]) end
      assert_raise ArgumentError, fn -> after_answers([{:http_status, "503"}]) end
    end
  end

  describe "an answer that changes nothing" do
    test "a query error and a deadline cut leave the status as it was" do
      status = after_answers([:timeout, {:limit, at(600)}])

      for answer <- [{:query_error, 200}, {:query_error, 203}, {:query_error, 300}, :deadline] do
        assert {answer, IndexerStatus.transition(status, answer, at(5))} == {answer, status}
      end
    end
  end

  describe "record/3 and read/1" do
    test "a success 5 minutes after a failure writes, also when nothing else changes" do
      indexer = indexer!()
      :written = IndexerStatus.record(indexer, :success, @now)
      # A limit leaves the level at 0, and a success while it runs leaves it, so the later
      # success changes no field but the last success.
      :written = IndexerStatus.record(indexer, {:limit, at(3600)}, at(60))

      assert IndexerStatus.record(indexer, :success, at(5 * 60)) == :written
      assert last_success(indexer) == ~U[2026-11-26 12:05:00Z]
      assert %{backoff: :limit, level: 0} = IndexerStatus.read([indexer])[indexer.id]
    end

    test "a query error or a deadline cut with no row, or with a current row, writes nothing" do
      for answer <- [{:query_error, 201}, :deadline] do
        indexer = indexer!()
        assert {answer, recorded(indexer, answer, @now)} == {answer, {:unchanged, []}}
        assert {answer, full_row(indexer.id)} == {answer, []}

        :written = IndexerStatus.record(indexer, :timeout, @now)
        before = full_row(indexer.id)
        assert {answer, recorded(indexer, answer, at(5))} == {answer, {:unchanged, []}}
        assert {answer, full_row(indexer.id)} == {answer, before}
      end
    end
  end

  defp last_success(indexer), do: IndexerStatus.read([indexer])[indexer.id].last_success_at

  # `record/3`'s answer, and each INSERT, UPDATE or DELETE on the status table that this process
  # sent during it, so a test sees a write that leaves every column as it was. The handler runs
  # in the process that sends the query and keeps this process's own, since an async test
  # beside it writes the same table.
  defp recorded(indexer, answer, now) do
    ref = make_ref()
    test = self()

    :telemetry.attach(
      ref,
      [:cinder, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test and status_write?(query), do: send(test, {ref, query})
      end,
      nil
    )

    try do
      result = IndexerStatus.record(indexer, answer, now)
      {result, drain_writes(ref)}
    after
      :telemetry.detach(ref)
    end
  end

  defp status_write?(query),
    do: query =~ ~r/^\s*(INSERT|UPDATE|DELETE)\b/i and query =~ "native_indexer_status"

  defp drain_writes(ref) do
    receive do
      {^ref, query} -> [query | drain_writes(ref)]
    after
      0 -> []
    end
  end

  # Every column of the row, `SELECT *`, the last Test and the last partial included.
  defp full_row(id) do
    %{rows: rows} =
      Repo.query!("SELECT * FROM native_indexer_status WHERE configured_indexer_id = ?", [id])

    rows
  end
end
