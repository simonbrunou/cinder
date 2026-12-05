defmodule Cinder.Download.PollerSkeleton.PassLog do
  @moduledoc """
  The store a stateless `Cinder.Download.PollerSkeleton` worker keeps its last pass in when it
  passes `pass_log:` (#2115), so its schedule outlives a restart. `Cinder.Subtitles.SweepRun` is
  the one implementation.

  The skeleton calls each callback from the worker process under a guard that logs a warning on a
  raise, a throw or an exit and carries on, so a callback may raise on any failure.
  """

  @typedoc "The last pass: when it started, and when it returned (`nil` until one has)."
  @type pass :: %{started_at: DateTime.t(), finished_at: DateTime.t() | nil}

  @doc "The stored last pass, `nil` when none is stored."
  @callback load() :: pass() | nil

  @doc "Stores the start of a pass, keeping the stored finish."
  @callback record_start(started_at :: DateTime.t()) :: :ok

  @doc "Stores a pass that returned: its start and its finish."
  @callback record_finish(started_at :: DateTime.t(), finished_at :: DateTime.t()) :: :ok
end
