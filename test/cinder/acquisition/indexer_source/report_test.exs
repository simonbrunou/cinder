defmodule Cinder.Acquisition.IndexerSource.ReportTest do
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.IndexerSource.Report

  @until ~U[2030-01-01 00:00:00Z]
  @later ~U[2030-01-02 00:00:00Z]

  defp one(outcome, key \\ {"native", 1}, name \\ "Indexer One"),
    do: Report.put(Report.new(), key, name, outcome)

  defp outcome(report, key \\ {"native", 1}), do: report.indexers[key].outcome

  describe "the closed set of outcomes" do
    @valid [
      :asked,
      {:not_asked, :caps},
      {:not_asked, {:not_supported, :html_search}},
      {:not_asked, {:not_supported, {:login, :form}}},
      {:skipped, {:backoff, @until}},
      {:skipped, :deadline},
      {:failed, :timeout},
      {:failed, :dns},
      {:failed, :connection_refused},
      {:failed, :connection_failed},
      {:failed, {:http_status, 503}},
      {:failed, :bad_response},
      {:failed, :too_large},
      {:failed, {:indexer_error, 900}},
      {:failed, {:limit, @later}},
      {:failed, {:limit, nil}},
      {:failed, :rejected_credentials},
      {:failed, :challenge},
      {:failed, :crashed},
      # #2000's dropped pool checkout in a search process.
      {:failed, :database_unavailable},
      # #1682's FlareSolverr step.
      {:failed, :cloudflare_challenge},
      {:failed, :flaresolverr_url_not_set},
      {:failed, :flaresolverr_failed},
      {:failed, :flaresolverr_off_host}
    ]

    @invalid [
      :failed,
      {:asked, :timeout},
      {:not_asked, :deadline},
      {:not_asked, {:not_supported, "html_search"}},
      {:not_asked, {:not_supported, {:login, "form"}}},
      {:not_asked, {:not_supported, {}}},
      {:skipped, :timeout},
      {:skipped, {:backoff, "2030-01-01"}},
      {:skipped, {:limit, @until}},
      {:failed, :caps},
      {:failed, :deadline},
      {:failed, {:http_status, "503"}},
      {:failed, {:http_status, 99}},
      {:failed, {:http_status, 600}},
      {:failed, {:indexer_error, "900"}},
      {:failed, {:limit, 1_900_000_000}},
      {:failed, {:limit, "2030-01-01"}},
      {:skipped, {:limit, nil}},
      {:failed, {:backoff, @until}},
      {:failed, "https://indexer.example/api?apikey=secret"},
      {:failed, {:bad_response, "<html>body</html>"}}
    ]

    test "put/4 records an outcome of the set and raises on any other" do
      for outcome <- @valid, do: assert(outcome(one(outcome)) == outcome)

      for outcome <- @invalid do
        assert_raise ArgumentError, fn -> one(outcome) end
      end
    end
  end

  describe "combine/1" do
    defp backing_off(at), do: {:error, {:indexers_backing_off, at}}
    defp unanswered(report), do: {:error, {:no_indexer_answered, report}}

    test "with some call answering, a backoff or :no_indexers adds nothing" do
      assert {:ok, [[:a]], report} =
               Report.combine([
                 {:ok, [:a], Report.new()},
                 backing_off(@until),
                 {:error, :no_indexers}
               ])

      assert report == Report.new()
      refute Report.incomplete?(report)
    end

    test "a one-call search's error comes back unchanged" do
      report = one({:failed, :timeout})
      assert Report.combine([unanswered(report)]) == unanswered(report)
    end
  end
end
