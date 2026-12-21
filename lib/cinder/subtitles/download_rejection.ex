defmodule Cinder.Subtitles.DownloadRejection do
  @moduledoc """
  The OpenSubtitles files whose downloaded content `Cinder.Subtitles.Sync.Timing.validate/2`
  rejected, one row per `file_id` (#2232). While a row holds, `Cinder.Subtitles` picks among the
  search's other results, for any video and any language. A download can use up a daily quota,
  and the search kept ranking the same rejected file first.

  A rejection holds for 30 days from the last time the content failed the check, not for good: one
  HTML error page would otherwise lose a good file. The file may then be downloaded again, and only
  a new rejection starts a new 30 days.

  Only content that came back is judged here. A download that failed (an HTTP error, a timeout, a
  spent quota) stores nothing. `reason` is the code of
  `Cinder.Subtitles.Sync.TimingGrammar.srt_fault/1`.
  """
  use Ecto.Schema

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Cinder.Repo

  @holds_days 30

  @type t :: %__MODULE__{}

  @primary_key {:file_id, :string, autogenerate: false}
  schema "subtitle_download_rejections" do
    field :reason, :string
    field :rejected_at, :utc_datetime
  end

  @doc "`results` without the ones whose file is rejected and still held."
  @spec without_held([map()]) :: [map()]
  def without_held(results) do
    since = DateTime.add(DateTime.utc_now(:second), -@holds_days, :day)
    ids = Enum.map(results, &to_string(&1.file_id))

    held =
      Repo.all(
        from rejection in __MODULE__,
          where: rejection.file_id in ^ids and rejection.rejected_at > ^since,
          select: rejection.file_id
      )

    Enum.reject(results, &(to_string(&1.file_id) in held))
  end

  @doc """
  Records that the content of `file_id` was rejected now. A repeat refreshes the date. A failed
  write is logged and the fetch goes on: the next one may download the file again.
  """
  @spec reject(term(), atom()) :: :ok
  def reject(file_id, reason) do
    Repo.insert!(
      %__MODULE__{
        file_id: to_string(file_id),
        reason: Atom.to_string(reason),
        rejected_at: DateTime.utc_now(:second)
      },
      on_conflict: {:replace, [:reason, :rejected_at]},
      conflict_target: :file_id
    )

    :ok
  rescue
    error ->
      Logger.warning("subtitle download rejection store failed: #{inspect(error)}")
      :ok
  end
end
