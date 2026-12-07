defmodule Cinder.Download.ProgressTest do
  use ExUnit.Case, async: true

  alias Cinder.Download.Progress

  describe "changes/3 on a client-wide pause" do
    @now ~U[2026-11-23 12:00:00Z]

    defp row(attrs) do
      Map.merge(
        %{
          download_progress: 0.0,
          download_speed: nil,
          download_eta: nil,
          download_paused_at: nil,
          download_progress_at: DateTime.add(@now, -1, :hour)
        },
        attrs
      )
    end

    test "a later paused report changes nothing" do
      paused = row(%{download_paused_at: DateTime.add(@now, -5, :minute)})

      assert Progress.changes(paused, %{client_paused: true}, @now) == %{}
    end

    test "a resume after progress during the pause leaves the clock at now, never past it" do
      paused =
        row(%{
          download_paused_at: DateTime.add(@now, -2, :hour),
          download_progress_at: DateTime.add(@now, -1, :hour)
        })

      assert Progress.changes(paused, %{client_paused: false}, @now) ==
               %{download_paused_at: nil, download_progress_at: @now}
    end

    test "a resume on a row with no clock starts the clock at now" do
      paused =
        row(%{download_progress_at: nil, download_paused_at: DateTime.add(@now, -1, :hour)})

      assert Progress.changes(paused, %{client_paused: false}, @now) ==
               %{download_paused_at: nil, download_progress_at: @now}
    end

    test "a running report on a row that is not paused changes nothing" do
      assert Progress.changes(row(%{}), %{client_paused: false}, @now) == %{}
    end

    test "a first sighting on a row with no clock dates the pause from now" do
      assert Progress.changes(row(%{download_progress_at: nil}), %{client_paused: true}, @now) ==
               %{download_paused_at: @now}
    end
  end
end
