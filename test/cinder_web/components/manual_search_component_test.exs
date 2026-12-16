defmodule CinderWeb.ManualSearchComponentTest do
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Cinder.Acquisition.IndexerSource.Report
  alias Cinder.Acquisition.Release
  alias Cinder.Catalog.{Movie, Series}
  alias CinderWeb.ManualSearchComponent
  alias Phoenix.LiveView.Socket

  # A pre-seeded `results:` assign makes update/2 skip the async indexer fetch, so the panel can be
  # rendered and asserted without a host LiveView. The async path is covered in Tasks 12/13.
  defp render_panel(assigns) do
    render_component(ManualSearchComponent, Map.merge(%{id: "ms"}, assigns))
  end

  # A row as `Cinder.Acquisition.ReleaseJudge` builds it; the panel reads these three keys.
  defp row(release, verdict \\ :ok, audio \\ nil),
    do: %{release: release, verdict: verdict, audio: audio}

  test "every row badges its language against the title's audio pick, untagged included" do
    html =
      render_panel(%{
        mode: :movie,
        target: %Movie{
          id: 1,
          status: :requested,
          imdb_id: "tt1",
          title: "Film",
          preferred_language: "french",
          original_language: "en"
        },
        results: [
          row(
            %Release{
              title: "Le film",
              resolution: "1080p",
              protocol: :torrent,
              language: "FRENCH"
            },
            :ok,
            :match
          ),
          row(
            %Release{title: "The film", resolution: "1080p", protocol: :torrent},
            :ok,
            :mismatch
          )
        ]
      })

    # The untagged row is English by scene convention, so a strict french pick drops it and the
    # badge says so; an untagged row with no badge would read as "no opinion".
    assert html =~ "untagged"
    assert html =~ "badge-warning"
    assert html =~ "Doesn&#39;t match this title&#39;s audio pick"
    assert html =~ "Matches this title&#39;s audio pick"
    # Not colour alone: the mismatch carries an icon and screen-reader text (WCAG 1.4.1).
    assert html =~ "hero-exclamation-triangle-mini"
    assert html =~ "sr-only"
  end

  # `:assumed` is the release judge's word for an untagged release a movie or season pool kept
  # under a soft pick (#191, #882): not a match, but not a rejection either. Which rows carry which
  # fact is the judge's to decide (`Cinder.Acquisition.ReleaseJudgeTest`); the panel only says it.
  test "an assumed release says why it is kept without a warning" do
    targets = [
      {:movie, %Movie{id: 1, status: :requested, imdb_id: "tt1", title: "Guru"}},
      {:tv, %Series{id: 1, title: "Guru", media_profile: :standard}}
    ]

    for {mode, target} <- targets do
      html =
        render_panel(%{
          mode: mode,
          target: target,
          results: [
            row(%Release{title: "Guru.S01.1080p.WEB.H264-FW", protocol: :torrent}, :ok, :assumed)
          ]
        })

      assert html =~ "untagged", inspect(mode)
      refute html =~ "badge-warning", inspect(mode)
      refute html =~ "Doesn&#39;t match", inspect(mode)
      assert html =~ "assumed to be the original audio", inspect(mode)
    end
  end

  test "a wrong-protocol release is listed but not grabbable" do
    html =
      render_panel(%{
        mode: :movie,
        target: %Movie{id: 1, status: :requested, imdb_id: "tt1", title: "M"},
        results: [
          row(
            %Release{title: "Usenet only", resolution: "1080p", protocol: :usenet},
            {:rejected, :wrong_protocol}
          )
        ]
      })

    assert html =~ "Usenet only"
    assert html =~ "no client for protocol"
    # No grab control rendered for an ungrabbable release.
    refute html =~ "phx-value-index"
  end

  test "a blocked-term verdict remains manually grabbable" do
    html =
      render_panel(%{
        mode: :movie,
        target: %Movie{id: 1, status: :requested, imdb_id: "tt1", title: "M"},
        results: [
          row(
            %Release{title: "Movie.CAM", resolution: "1080p", protocol: :torrent},
            {:rejected, :blocked_term}
          )
        ]
      })

    assert html =~ "contains a blocked term"
    assert html =~ ~s(phx-value-index="0")
  end

  test "Anime policy verdicts stay overridable while unsafe mappings are not grabbable" do
    html =
      render_panel(%{
        mode: :tv,
        target: %Series{id: 1, title: "Anime", media_profile: :anime},
        season_number: 0,
        results: [
          row(
            %Release{title: "Blocked", resolution: "1080p", protocol: :torrent},
            {:rejected, :blocked_anime_group}
          ),
          row(
            %Release{title: "Audio", resolution: "1080p", protocol: :torrent},
            {:rejected, :contradictory_audio}
          ),
          row(
            %Release{title: "Subtitles", resolution: "1080p", protocol: :torrent},
            {:rejected, :contradictory_subtitles}
          ),
          row(
            %Release{title: "Waiting", resolution: "1080p", protocol: :torrent},
            {:rejected, :awaiting_preferred_group}
          ),
          row(
            %Release{title: "Undated", resolution: "1080p", protocol: :torrent},
            {:rejected, :publication_time_required}
          ),
          row(
            %Release{title: "Unresolved", resolution: "1080p", protocol: :torrent},
            {:rejected, :unsafe_anime_mapping}
          ),
          row(
            %Release{title: "OVA", resolution: "1080p", protocol: :torrent},
            {:rejected, :special_release}
          )
        ]
      })

    assert html =~ "blocked anime group"
    assert html =~ "contradictory audio"
    assert html =~ "contradictory subtitles"
    assert html =~ "awaiting preferred group"
    assert html =~ "publication time required"
    assert html =~ "stable episode mapping required"
    assert html =~ "special, manual grab only"

    for index <- [0, 1, 2, 3, 4, 6], do: assert(html =~ ~s(phx-value-index="#{index}"))
    refute html =~ ~s(phx-value-index="5")
  end

  test "a grab from a previous list cannot pick the release now at the same index" do
    movie = %Movie{id: 1, title: "Class Reunion", status: :no_match}
    original = row(%Release{title: "Tas.pas.change.2025.FRENCH.1080p.WEB"})
    other = row(%Release{title: "Autre.Film.2025.FRENCH.1080p.WEB"})
    assigns = %{id: "ms", mode: :movie, target: movie, results: [other, original]}
    {:ok, first} = ManualSearchComponent.update(assigns, %Socket{})
    delayed = first_grab_params(first)

    refreshed = %{movie | localizations: %{"fr" => %{"original_title" => "T'as pas changé"}}}
    updated = %{assigns | target: refreshed, results: [original, other]}
    {:ok, current} = ManualSearchComponent.update(updated, first)

    ManualSearchComponent.handle_event("grab", delayed, current)
    refute_received {:manual_grab, _, _, _}

    ManualSearchComponent.handle_event("grab", first_grab_params(current), current)

    assert_received {:manual_grab, :movie, ^refreshed,
                     %Release{title: "Tas.pas.change.2025.FRENCH.1080p.WEB"}}
  end

  defp first_grab_params(socket) do
    [attrs] =
      socket.assigns
      |> Map.put(:myself, %Phoenix.LiveComponent.CID{cid: 1})
      |> ManualSearchComponent.render()
      |> rendered_to_string()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("li:first-child button")
      |> LazyHTML.attributes()

    for {"phx-value-" <> key, value} <- attrs, into: %{}, do: {key, value}
  end

  test "switching from an Anime target to Standard clears stale release state" do
    old_target = %Series{id: 1, title: "Anime", media_profile: :anime}

    old_release = %Release{
      title: "Anime whole-series result",
      episodes: nil,
      mapping_snapshot: %{"version" => 2}
    }

    socket = %Socket{
      assigns: %{
        __changed__: %{},
        id: "ms",
        mode: :tv,
        target: old_target,
        season_number: 0,
        state: :loaded,
        results: [row(old_release)],
        confirming: "0"
      }
    }

    new_assigns = %{
      id: "ms",
      mode: :tv,
      target: %Series{id: 2, title: "Standard", media_profile: :standard},
      season_number: 1
    }

    assert {:ok, updated} = ManualSearchComponent.update(new_assigns, socket)
    assert updated.assigns.state == :loading
    assert updated.assigns.results == []
    assert updated.assigns.confirming == nil
  end

  describe "what the search's report and error say (#1648)" do
    setup do
      # Asia/Tokyo is UTC+9 all year, so a household time differs from UTC's by a fixed amount.
      Cinder.ConfigCase.put_env(:household_timezone, "Asia/Tokyo")
      :ok
    end

    @movie %Movie{id: 1, status: :requested, imdb_id: "tt1", title: "M"}

    # The text of every element `selector` matches in `html`, whitespace collapsed.
    defp texts(html, selector) do
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
    end

    defp report(entries, failed_calls \\ 0) do
      report =
        Enum.reduce(entries, Report.new(), fn {id, name, outcome}, acc ->
          Report.put(acc, {"native", id}, name, outcome)
        end)

      %{report | failed_calls: failed_calls}
    end

    test "each row shows its release's indexer name; a row with none shows nothing" do
      html =
        render_panel(%{
          mode: :movie,
          target: @movie,
          results: [
            row(%Release{title: "Named", protocol: :torrent, indexer_name: "NZBgeek"}),
            row(%Release{title: "Unnamed", protocol: :torrent, indexer_name: nil}),
            row(%Release{title: "Blank", protocol: :torrent, indexer_name: ""})
          ]
        })

      # Neither a nil nor a blank name renders an element.
      assert texts(html, "#ms li [data-indexer]") == ["NZBgeek"]
      assert [named, unnamed, _blank] = texts(html, "#ms li")
      assert named =~ "Named NZBgeek"
      refute unnamed =~ "NZBgeek"
    end

    test "handle_async keeps the rows, the report and the error reason" do
      socket = %Socket{assigns: %{__changed__: %{}, state: :loading, results: []}}
      rows = [row(%Release{title: "Found", protocol: :torrent})]
      answered = report([{1, "One", {:failed, :timeout}}])

      assert {:noreply, loaded} =
               ManualSearchComponent.handle_async(
                 :search,
                 {:ok, {:ok, rows, answered}},
                 socket
               )

      assert %{state: :loaded, results: ^rows, report: ^answered, error: nil} = loaded.assigns

      assert {:noreply, failed} =
               ManualSearchComponent.handle_async(:search, {:ok, {:error, :no_indexers}}, loaded)

      assert %{state: :error, error: :no_indexers} = failed.assigns
      assert failed.assigns.report == Report.new()

      assert {:noreply, exited} =
               ManualSearchComponent.handle_async(:search, {:exit, :killed}, loaded)

      assert %{state: :error, error: {:exit, :killed}} = exited.assigns
      assert exited.assigns.report == Report.new()
    end
  end

  describe "the live region around the search's lines (#1722)" do
    defp query(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

    test "the rows and their Grab buttons sit outside the region" do
      html =
        render_panel(%{
          mode: :movie,
          target: @movie,
          results: [row(%Release{title: "Found", protocol: :torrent})]
        })

      assert Enum.count(query(html, "#ms-status")) == 1
      assert Enum.count(query(html, "#ms li")) == 1
      assert Enum.count(query(html, "#ms li button")) == 1
      assert Enum.empty?(query(html, "#ms-status li"))
      assert Enum.empty?(query(html, "#ms-status button"))
      assert texts(html, "#ms-status") == [""]
    end
  end
end
