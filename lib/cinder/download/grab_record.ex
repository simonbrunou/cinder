defmodule Cinder.Download.GrabRecord do
  @moduledoc """
  What one grab submitted, kept after its download intent and its owner row are gone (#1981): the
  intent's kind, target and episode ids, the download client's id and protocol, the release
  title, and the indexer source (`"prowlarr"` or `"native"`) and indexer id of the release, both
  `nil` when the intent stored no indexer id. The id is Prowlarr's own indexer id for a
  `"prowlarr"` record and a `configured_indexers` id for a `"native"` one.
  `Cinder.Download.IntentCompletion` is the one writer: it tries to write one row when an intent
  completes with an owner row. The intent's episode ids are recorded, not the owner's.
  `Cinder.Download.grab_records/2` reads the rows. Nothing updates or deletes one.

  It never copies the intent's `release` map, which holds the encrypted link and its origin.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "download_grab_records" do
    field :kind, Ecto.Enum, values: [:movie, :episode, :season_pack, :book_target]
    field :target_id, :integer
    field :episode_ids, {:array, :integer}, default: []
    field :remote_id, :string
    field :protocol, Ecto.Enum, values: [:torrent, :usenet]
    field :release_title, :string
    field :indexer_source, :string
    field :indexer_id, :integer

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
