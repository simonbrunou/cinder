# The household zone is a process-global `:cinder` env key (`Cinder.ConfigCase.put_env/2`), so
# this module is not async.
defmodule CinderWeb.SearchReportComponentsTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias Cinder.Acquisition.IndexerSource.Report
  alias Cinder.ConfigCase
  alias CinderWeb.SearchReportComponents

  # 10:00 on Jun 3 in Tokyo (UTC+9 all year), the household's "now" for every time below.
  @now ~U[2026-06-03 01:00:00Z]
  # 14:35 on Jun 3 in Tokyo: the household's today.
  @today_1435 ~U[2026-06-03 05:35:00Z]
  # 14:35 on Jun 5 in Tokyo.
  @later_1435 ~U[2026-06-05 05:35:00Z]

  setup do
    ConfigCase.put_env(:household_timezone, "Asia/Tokyo")
    Gettext.put_locale(CinderWeb.Gettext, "en")
    :ok
  end

  defp report(entries) do
    Enum.reduce(entries, Report.new(), fn {id, name, outcome}, acc ->
      Report.put(acc, {"native", id}, name, outcome)
    end)
  end

  defp render_line(report) do
    render_component(&SearchReportComponents.unanswered_indexers/1, %{
      id: "line",
      report: report,
      now: @now
    })
  end

  # The text of every element `selector` matches in `html`, whitespace collapsed.
  defp texts(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end

  describe "unanswered_indexers/1" do
    test "each reason tag of the report renders its own text" do
      table = [
        {{:failed, :timeout}, "timed out"},
        {{:failed, :dns}, "couldn't connect"},
        {{:failed, :connection_refused}, "couldn't connect"},
        {{:failed, :connection_failed}, "couldn't connect"},
        {{:failed, {:http_status, 503}}, "HTTP 503"},
        {{:failed, :bad_response}, "unreadable answer"},
        {{:failed, :too_large}, "answer too large"},
        {{:failed, {:indexer_error, 900}}, "error code 900"},
        {{:failed, {:limit, @today_1435}}, "limit reached, searching again at 14:35"},
        {{:failed, :rejected_credentials}, "credentials rejected"},
        {{:failed, :challenge}, "blocked by a challenge page"},
        {{:failed, :crashed}, "search crashed"},
        {{:failed, :database_unavailable}, "Cinder's database unavailable"},
        {{:failed, :parser_failed}, "page parser failed"},
        {{:failed, :regex_limit}, "regular expression limit reached"},
        {{:failed, :filter_output_cap}, "filter output cap reached"},
        {{:failed, :forbidden_address}, "address not allowed"},
        {{:failed, :secret_host}, "refused to send a credential to another host"},
        {{:failed, :too_many_redirects}, "too many redirects"},
        {{:failed, :definition_error}, "definition error"},
        {{:failed, :invalid_json}, "invalid JSON answer"},
        {{:failed, :invalid_xml}, "invalid XML answer"},
        {{:failed, :xml_dtd}, "XML answer with a DTD refused"},
        {{:failed, :no_results_list}, "no results list in the answer"},
        {{:failed, :cloudflare_challenge}, "blocked by a Cloudflare or DDoS-Guard challenge"},
        {{:failed, :flaresolverr_url_not_set}, "no FlareSolverr URL saved"},
        {{:failed, :flaresolverr_failed}, "FlareSolverr call failed"},
        {{:failed, :flaresolverr_off_host}, "FlareSolverr answered from another host"},
        {{:skipped, {:backoff, @today_1435}}, "waiting until 14:35"},
        {{:skipped, :deadline}, "cut off by the search deadline"}
      ]

      for {outcome, reason} <- table do
        html = render_line(report([{1, "One", outcome}]))

        assert texts(html, "#line") == ["Not every indexer answered: One (#{reason})."],
               "outcome #{inspect(outcome)}"
      end
    end

    test "the French catalog words each time sentence for today and for another day" do
      Gettext.put_locale(CinderWeb.Gettext, "fr")

      today =
        render_line(
          report([
            {1, "One", {:failed, {:limit, @today_1435}}},
            {2, "Two", {:skipped, {:backoff, @today_1435}}}
          ])
        )

      later =
        render_line(
          report([
            {1, "One", {:failed, {:limit, @later_1435}}},
            {2, "Two", {:skipped, {:backoff, @later_1435}}}
          ])
        )

      assert texts(today, "#line") == [
               "Certains indexeurs n'ont pas répondu : One (limite atteinte, nouvelle recherche " <>
                 "à 14:35), Two (en attente jusqu'à 14:35)."
             ]

      assert texts(later, "#line") == [
               "Certains indexeurs n'ont pas répondu : One (limite atteinte, nouvelle recherche " <>
                 "le 5 juin à 14:35), Two (en attente jusqu'au 5 juin à 14:35)."
             ]

      assert SearchReportComponents.search_error_text({:indexers_backing_off, @today_1435}, @now) ==
               "Tous les indexeurs sont en attente jusqu'à 14:35."

      assert SearchReportComponents.search_error_text({:indexers_backing_off, @later_1435}, @now) ==
               "Tous les indexeurs sont en attente jusqu'au 5 juin à 14:35."
    after
      Gettext.put_locale(CinderWeb.Gettext, "en")
    end

    test "a reason outside the known tags shows the name alone, never the term" do
      odd = %Report{
        indexers: %{
          {"native", 1} => %{name: "Odd", outcome: {:failed, :some_new_reason}},
          {"native", 2} => %{name: "Odder", outcome: {:skipped, {:backoff, :not_a_datetime}}}
        }
      }

      html = render_line(odd)

      assert texts(html, "#line") == ["Not every indexer answered: Odd, Odder."]
      refute html =~ "some_new_reason"
      refute html =~ "not_a_datetime"
    end
  end
end
