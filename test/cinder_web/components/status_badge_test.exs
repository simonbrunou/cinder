defmodule CinderWeb.StatusBadgeTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias CinderWeb.CoreComponents

  defp badge(assigns), do: render_component(&CoreComponents.status_badge/1, assigns)

  describe "a download paused by its client" do
    @paused_at ~U[2026-11-23 10:00:00Z]

    test "says so in its label, icon and progress bar, with the progress kept" do
      for {kind, status} <- [{:movie, :downloading}, {:movie, :upgrading}, {:grab, :downloading}] do
        html = badge(%{kind: kind, status: status, progress: 0.42, paused_at: @paused_at})

        assert html =~ "Paused by download client"
        assert html =~ "hero-pause-circle"
        assert html =~ ~r/<progress[^>]*aria-label="Paused by download client"/
        assert html =~ "progress-warning"
        assert html =~ "42%"
        refute html =~ "Downloading"
      end
    end
  end

  test "operation badges render progress while request badges stay compact" do
    html =
      badge(%{
        kind: :movie,
        status: :downloading,
        progress: 0.42,
        speed: 1_500_000,
        eta: 90
      })

    assert html =~ "<progress"
    assert html =~ ~r/<progress[^>]*aria-label="Downloading"/
    assert html =~ "42%"
    assert html =~ "1.5 MB/s"
    assert html =~ "1m 30s remaining"

    assert badge(%{kind: :movie, status: :searching}) =~ "aria-label=\"Searching\""
    assert badge(%{kind: :movie, status: :downloaded}) =~ "Importing"
    assert badge(%{kind: :grab, status: :downloaded}) =~ "Importing"

    request = badge(%{kind: :request, status: :pending})
    assert request =~ "badge"
    refute request =~ "<progress"
  end

  test "health_reason unwraps wrapped error shapes into human strings" do
    f = &CinderWeb.CoreComponents.health_reason/1
    assert f.(%Req.TransportError{reason: :econnrefused}) == "Connection refused"
    assert f.(:not_configured) == "Not configured"
    assert f.({:status, 401}) == "Authentication failed"
    assert f.(%CaseClauseError{term: nil}) == "Check failed"

    assert f.({:path_mapping_local_prefix_unreadable, "/missing"}) ==
             "Local path prefix is not an existing readable directory: /missing"
  end

  test "an unmapped status falls back to a neutral badge instead of raising" do
    html = badge(%{kind: :movie, status: :some_new_state})
    assert html =~ "badge-neutral"
    assert html =~ "Some new state"
  end
end
