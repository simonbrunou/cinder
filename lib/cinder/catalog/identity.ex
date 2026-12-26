defmodule Cinder.Catalog.Identity do
  @moduledoc "Source-scoped Catalog identity writes."

  import Ecto.Query

  alias Cinder.Catalog.{
    Episode,
    EpisodeCoordinate,
    EpisodeCoordinateMembership,
    Events,
    Movie,
    Series,
    TitleAlias
  }

  alias Cinder.Repo

  def list_aliases(owner) do
    Repo.all(from a in owner_aliases(owner), order_by: [asc: a.id])
  end

  def save_manual_alias(owner, attrs) do
    owner
    |> alias_struct()
    |> TitleAlias.changeset(manual_alias_attrs(attrs))
    |> Repo.insert()
    |> broadcast_owner(owner)
  end

  def update_manual_alias(owner, id, attrs) do
    case Repo.one(from a in owner_aliases(owner), where: a.id == ^id and a.precedence == :manual) do
      %TitleAlias{} = alias_record ->
        alias_record
        |> TitleAlias.changeset(manual_alias_attrs(attrs))
        |> Repo.update()
        |> broadcast_owner(owner)

      nil ->
        {:error, :not_manual_alias}
    end
  end

  def delete_manual_alias(owner, id) do
    case Repo.one(from a in owner_aliases(owner), where: a.id == ^id and a.precedence == :manual) do
      %TitleAlias{} = alias_record -> alias_record |> Repo.delete() |> broadcast_owner(owner)
      nil -> {:error, :not_manual_alias}
    end
  end

  # Post-commit, one announcement per write (`Cinder.Catalog.Events`): a movie owner carries the
  # full struct, a series owner just its id. Skipped entirely on `{:error, _}` so a failed write
  # never fires a stale broadcast.
  defp broadcast_owner({:ok, _} = ok, %Movie{} = movie) do
    Events.movie_updated(movie)
    ok
  end

  defp broadcast_owner({:ok, _} = ok, %Series{id: id}) do
    Events.series_updated(id)
    ok
  end

  defp broadcast_owner({:error, _} = error, _owner), do: error

  def replace_provider_aliases(owner, source, namespace, precedence, aliases) do
    Repo.transaction(fn ->
      Repo.delete_all(
        from a in owner_aliases(owner),
          where: a.source == ^source and a.namespace == ^namespace and a.precedence != :manual
      )

      aliases
      |> Enum.uniq_by(&TitleAlias.normalize(&1.title))
      |> Enum.map(fn attrs ->
        attrs =
          attrs
          |> Map.new()
          |> Map.merge(%{source: source, namespace: namespace, precedence: precedence})

        owner
        |> alias_struct()
        |> TitleAlias.changeset(attrs)
        |> insert_or_rollback()
      end)
    end)
  end

  def list_coordinates(series), do: list_coordinates(series, [:episode])

  def list_acquisition_coordinates(series), do: list_coordinates(series, [])

  defp list_coordinates(%Series{id: series_id}, preloads) do
    memberships = from m in EpisodeCoordinateMembership, order_by: m.position, preload: ^preloads

    Repo.all(
      from c in EpisodeCoordinate,
        where: c.series_id == ^series_id,
        order_by: [asc: c.id],
        preload: [memberships: ^memberships]
    )
  end

  # `scheme`-scoped: A6 lets two schemes ("absolute", "scene") share one namespace (a TMDB group
  # id used both ways), so the delete must not wipe one scheme's rows when the other resyncs.
  def replace_provider_coordinates(%Series{} = series, source, namespace, scheme, coordinates) do
    Repo.transaction(fn ->
      Repo.delete_all(
        from c in EpisodeCoordinate,
          where:
            c.series_id == ^series.id and c.source == ^source and
              c.namespace == ^namespace and c.scheme == ^scheme and c.precedence != :manual
      )

      manual_coordinates =
        Repo.all(
          from c in EpisodeCoordinate,
            where:
              c.series_id == ^series.id and c.source == ^source and
                c.namespace == ^namespace and c.scheme == ^scheme and c.precedence == :manual
        )

      refresh_manual_scope_titles(manual_coordinates, coordinates)
      manual_values = MapSet.new(manual_coordinates, & &1.canonical_value)

      # Never guess over an operator correction: the surviving manual identity wins.
      coordinates
      |> Enum.reject(&MapSet.member?(manual_values, Map.fetch!(&1, :canonical_value)))
      |> Enum.map(fn coordinate ->
        {episode_ids, attrs} = Map.pop!(coordinate, :episode_ids)

        attrs =
          attrs
          |> Map.new()
          |> Map.merge(%{source: source, namespace: namespace})

        put_coordinate_or_rollback(series, attrs, episode_ids)
      end)
    end)
  end

  # Manual memberships and precedence are immutable provider corrections, but scope_title is
  # replaceable provider subgroup evidence. Refresh it in the same transaction (or clear it when
  # the provider no longer reports that value) so promoted/pre-migration rows cannot keep stale or
  # NULL scope evidence forever.
  defp refresh_manual_scope_titles(manual_coordinates, incoming_coordinates) do
    incoming_scope_by_value =
      incoming_coordinates
      |> Enum.group_by(&Map.fetch!(&1, :canonical_value))
      |> Map.new(fn {canonical_value, matching} ->
        scope_titles = matching |> Enum.map(&Map.get(&1, :scope_title)) |> Enum.uniq()
        {canonical_value, if(length(scope_titles) == 1, do: hd(scope_titles))}
      end)

    Enum.each(manual_coordinates, fn manual ->
      scope_title = Map.get(incoming_scope_by_value, manual.canonical_value)

      manual
      |> EpisodeCoordinate.changeset(%{scope_title: scope_title})
      |> update_or_rollback()
    end)
  end

  @doc """
  Binds one provider coordinate to an operator-selected episode as a manual mapping.

  An existing inferred/curated coordinate is promoted and rebound in place; manual precedence
  keeps the operator's decision safe from later provider refreshes.
  """
  def bind_manual_coordinate(%Series{} = series, attrs, %Episode{} = episode) do
    Repo.transaction(fn ->
      unless Repo.exists?(
               from e in Episode,
                 join: season in assoc(e, :season),
                 where: e.id == ^episode.id and season.series_id == ^series.id
             ),
             do: Repo.rollback(:episode_series_mismatch)

      identity = Map.take(attrs, [:source, :scheme, :namespace, :canonical_value])

      coordinate =
        Repo.one(
          from c in EpisodeCoordinate,
            where:
              c.series_id == ^series.id and c.source == ^identity.source and
                c.scheme == ^identity.scheme and c.namespace == ^identity.namespace and
                c.canonical_value == ^identity.canonical_value
        )

      coordinate =
        if coordinate do
          coordinate
          |> EpisodeCoordinate.changeset(%{precedence: :manual})
          |> update_or_rollback()
        else
          put_coordinate_or_rollback(
            series,
            Map.put(identity, :precedence, :manual),
            [episode.id]
          )
        end

      Repo.delete_all(
        from m in EpisodeCoordinateMembership,
          where: m.episode_coordinate_id == ^coordinate.id
      )

      put_membership_or_rollback(coordinate.id, episode.id, 0)
      Repo.preload(coordinate, [memberships: [:episode]], force: true)
    end)
  end

  @sqlite_rowids -9_223_372_036_854_775_808..9_223_372_036_854_775_807

  def put_provider_classifications(source, classifications) do
    Repo.transaction(fn ->
      if is_list(classifications) do
        classifications
        |> Stream.chunk_every(500)
        |> Enum.each(&put_classification_batch(source, &1))
      else
        # A lazy input may fail or read a prior update as it yields the next classification.
        Enum.each(classifications, &put_provider_classification(source, &1))
      end
    end)
  end

  defp put_classification_batch(source, batch) do
    if Enum.all?(batch, &match?({id, _, _} when id in @sqlite_rowids, &1)) do
      ids = Enum.map(batch, &elem(&1, 0))

      episodes =
        Repo.all(from e in Episode, where: e.id in ^ids)
        |> Map.new(&{&1.id, &1})

      # A repeated ID must see the preceding update, including a new manual override.
      Enum.reduce(batch, episodes, fn {id, _, _} = input, by_id ->
        Map.put(by_id, id, put_provider_classification(source, input, by_id[id]))
      end)
    else
      # Let Repo.get cast each ID in order so a later bad input cannot mask an earlier refusal.
      Enum.each(batch, &put_provider_classification(source, &1))
    end
  end

  defp put_provider_classification(source, {id, _, _} = input) do
    put_provider_classification(source, input, Repo.get(Episode, id))
  end

  defp put_provider_classification(_, _, nil), do: nil
  defp put_provider_classification(_, _, %Episode{classification_source: "manual"} = ep), do: ep

  defp put_provider_classification(source, {_, classification, label}, episode) do
    episode
    |> Episode.provider_classification_changeset(%{
      classification: classification,
      classification_source: source,
      classification_label: label
    })
    |> Episode.keep_search_clock()
    |> update_or_rollback()
  end

  def classify_tmdb_episode(0, title) do
    cond do
      Regex.match?(~r/\b(NCOP|NCED|TRAILER|PROMO)\b/iu, title || "") -> {:extra, title}
      Regex.match?(~r/\bRECAP\b/iu, title || "") -> {:recap, title}
      true -> {:story_special, title}
    end
  end

  def classify_tmdb_episode(_season, _title), do: {:regular, nil}

  defp put_coordinate_or_rollback(%Series{id: series_id}, attrs, episode_ids) do
    unique_ids = Enum.uniq(episode_ids)

    episodes =
      Repo.all(
        from e in Episode,
          join: season in assoc(e, :season),
          where: e.id in ^unique_ids,
          select: {e, season.series_id}
      )

    if length(episodes) != length(unique_ids) or length(unique_ids) != length(episode_ids) or
         Enum.any?(episodes, fn {_episode, owner_id} -> owner_id != series_id end) do
      Repo.rollback(:episode_series_mismatch)
    end

    coordinate =
      %EpisodeCoordinate{series_id: series_id}
      |> EpisodeCoordinate.changeset(attrs)
      |> insert_or_rollback()

    episodes_by_id = Map.new(episodes, fn {episode, _} -> {episode.id, episode} end)

    memberships =
      episode_ids
      |> Enum.with_index()
      |> Enum.map(fn {episode_id, position} ->
        episode = Map.fetch!(episodes_by_id, episode_id)
        membership = put_membership_or_rollback(coordinate.id, episode.id, position)

        %{membership | episode: episode}
      end)

    %{coordinate | memberships: memberships}
  end

  defp put_membership_or_rollback(coordinate_id, episode_id, position) do
    %EpisodeCoordinateMembership{
      episode_coordinate_id: coordinate_id,
      episode_id: episode_id
    }
    |> EpisodeCoordinateMembership.changeset(%{position: position})
    |> insert_or_rollback()
  end

  defp owner_aliases(%Movie{id: id}), do: from(a in TitleAlias, where: a.movie_id == ^id)
  defp owner_aliases(%Series{id: id}), do: from(a in TitleAlias, where: a.series_id == ^id)

  defp alias_struct(%Movie{id: id}), do: %TitleAlias{movie_id: id}
  defp alias_struct(%Series{id: id}), do: %TitleAlias{series_id: id}

  defp manual_alias_attrs(attrs) do
    attrs
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.merge(%{"source" => "manual", "namespace" => "manual", "precedence" => :manual})
  end

  defp insert_or_rollback(changeset) do
    case Repo.insert(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp update_or_rollback(changeset) do
    case Repo.update(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end
end
