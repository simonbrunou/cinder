defmodule Cinder.Subtitles.SweepRun do
  @moduledoc """
  The last pass of the subtitle sweep (#2115): one row, id 1, that each pass overwrites. Only
  `Cinder.Subtitles.Sweeper` writes it, through the `pass_log:` hooks of
  `Cinder.Download.PollerSkeleton`, so the sweep's schedule outlives a restart.

  `started_at` is the start of the last pass whose start or finish write succeeded.
  `finished_at` is the end of the last pass that returned and whose finish write succeeded, a
  pass the 406 download quota halted included, and `nil` until one has. A pass a restart cut
  short leaves `started_at` after `finished_at`.
  """
  @behaviour Cinder.Download.PollerSkeleton.PassLog

  use Ecto.Schema

  alias Cinder.Repo

  @id 1

  @primary_key {:id, :integer, autogenerate: false}
  schema "subtitle_sweep_run" do
    field :started_at, :utc_datetime
    field :finished_at, :utc_datetime
  end

  @impl true
  def load do
    case Repo.get(__MODULE__, @id) do
      nil -> nil
      row -> %{started_at: row.started_at, finished_at: row.finished_at}
    end
  end

  @impl true
  def record_start(%DateTime{} = started_at) do
    started_at = DateTime.truncate(started_at, :second)
    upsert!(%{started_at: started_at, finished_at: nil}, started_at: started_at)
  end

  # Both times, so a pass whose start write failed still leaves its own start beside its finish.
  @impl true
  def record_finish(%DateTime{} = started_at, %DateTime{} = finished_at) do
    times = %{
      started_at: DateTime.truncate(started_at, :second),
      finished_at: DateTime.truncate(finished_at, :second)
    }

    upsert!(times, Map.to_list(times))
  end

  defp upsert!(fields, set) do
    Repo.insert!(struct(__MODULE__, Map.put(fields, :id, @id)),
      on_conflict: [set: set],
      conflict_target: :id
    )

    :ok
  end
end
