defmodule CinderWeb.SettingsIndexerSourceTest do
  # The "Indexer source" select at the top of the Indexers group of /settings (#1662): the switch
  # refusal `Cinder.Indexers.check_source_switch/2` answers and the source line under the
  # select. Native's clock is pinned, so the gate (`IndexerState.passes_gate?/1`) reads each
  # recorded answer at a fixed instant.
  #
  # Not async: each submit saves settings, which rewrite the `:cinder` env, and Native's clock is
  # app-wide.
  use CinderWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Cinder.NewznabFixtures, only: [indexer!: 2]

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.{ConfigCase, Settings}

  @now ~U[2026-11-26 12:00:00Z]

  @refusal "Built-in needs at least one enabled indexer that works or is waiting out a rate limit. Add, enable or test one below first."
  @searches_line "Searches go through Prowlarr. The indexers below can still be added, tested and imported; Cinder searches them once you switch to Built-in."

  setup :register_and_log_in_admin
  setup :reset_cinder_env

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp at(seconds), do: DateTime.add(@now, seconds, :second)

  defp record!(indexer, answers) do
    for {answer, seconds} <- answers do
      assert IndexerStatus.record(indexer, answer, at(seconds)) in [:written, :unchanged]
    end

    indexer
  end

  # An enabled indexer that fails the gate: a first answer that timed out starts a failure
  # backoff.
  defp failing_indexer!, do: indexer!(:newznab, "fail.example") |> record!([{:timeout, 0}])

  defp submit(lv, params) do
    lv |> form("#settings-form", params) |> render_submit()
  end

  defp source_error?(lv), do: has_element?(lv, "#indexer_source-error", @refusal)

  defp flash_error?(lv, text), do: has_element?(lv, "#flash-error", text)

  describe "a save that switches to Built-in" do
    test "is refused while no indexer passes the gate, and stores nothing", %{conn: conn} do
      :ok = Settings.save(%{"indexer_source" => "prowlarr"})
      failing_indexer!()
      {:ok, lv, _html} = live(conn, ~p"/settings")

      submit(lv, %{
        "indexer_source" => "native",
        "tmdb_token" => "new-token",
        "prowlarr_url" => "http://new:9696"
      })

      assert source_error?(lv)
      assert flash_error?(lv, @refusal)
      # The refusal keeps what the admin typed in the other fields.
      assert has_element?(lv, ~s(#prowlarr_url[value="http://new:9696"]))
      assert has_element?(lv, ~s(#indexer_source[aria-invalid="true"]))

      assert has_element?(
               lv,
               ~s(#indexer_source[aria-describedby="indexer_source-error indexer_source-help"])
             )

      assert has_element?(lv, ~s(#indexer_source option[value="native"][selected]))
      assert_push_event(lv, "focus-invalid", %{id: "indexer_source"})
      refute has_element?(lv, "#flash-info")
      assert Settings.get("indexer_source") == "prowlarr"
      assert Settings.get("tmdb_token") == nil

      # The source lines read the saved source, not the select's unsaved value.
      assert has_element?(lv, "#indexer_source-help", @searches_line)

      # The rule compares with the stored source again, not with the form the refusal kept. The
      # refusal also marks the submit's other rejected values (#1822).
      submit(lv, %{
        "indexer_source" => "native",
        "tmdb_token" => "new-token",
        "movies_min_size" => "-5"
      })

      assert source_error?(lv)
      assert has_element?(lv, "#movies_min_size-error")
      assert has_element?(lv, ~s(#movies_min_size[aria-invalid="true"]))
      assert has_element?(lv, ~s(#settings-group-releases[data-force-open="true"]))
      assert flash_error?(lv, @refusal <> " Not saved. Check: Movies: Min size (GB).")
      assert_push_event(lv, "focus-invalid", %{id: "indexer_source"})
      refute has_element?(lv, "#flash-info")
      assert Settings.get("indexer_source") == "prowlarr"
      assert Settings.get("tmdb_token") == nil
      assert Settings.get("movies_min_size") == nil
    end
  end

  test "a refused switch, then a source that is no option, shows the shape's message",
       %{conn: conn} do
    :ok = Settings.save(%{"indexer_source" => "prowlarr"})
    failing_indexer!()
    {:ok, lv, _html} = live(conn, ~p"/settings")

    submit(lv, %{"indexer_source" => "native"})
    assert source_error?(lv)

    render_hook(lv, "save", %{"indexer_source" => "builtin"})

    assert has_element?(lv, "#indexer_source-error", "Choose a listed indexer source.")
    refute source_error?(lv)
    assert Settings.get("indexer_source") == "prowlarr"
  end
end
