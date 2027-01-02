defmodule Cinder.Subtitles.TitleCard do
  @moduledoc """
  Checks an OpenSubtitles ID match for a single TV episode against the catalog (#2312).
  An opening card can identify a different episode even when the file has valid cue times.
  """

  alias Cinder.Acquisition.Language
  alias Cinder.Catalog
  alias Cinder.Catalog.TitleAlias
  alias Cinder.Locales
  alias Cinder.Subtitles.Sync.Timing

  @opening_ms 300_000
  @gap_ms 10_000

  # Resolve the canonical owner of the file, since a search can use scene numbering.
  @spec mismatch?(binary(), Path.t(), String.t()) :: boolean()
  def mismatch?(content, video, language) do
    with {:ok, times} <- Timing.cue_times(content, ".srt"),
         {:ok, texts} <- Timing.cue_texts(content, ".srt"),
         [card] <- opening_cards(times, texts),
         true <- String.length(card) >= 8 and String.contains?(card, " "),
         [episode] <- Catalog.list_episodes_at_path(video) do
      another_episode?(episode, TitleAlias.normalize(card), Language.normalize(language))
    else
      _unknown -> false
    end
  end

  # Require a gap on each side so a line in a conversation does not decide the episode.
  defp opening_cards(times, texts) do
    for [{{_, before}, _}, {{start, finish}, text}, {{following, _}, _}] <-
          Enum.chunk_every(Enum.zip(times, texts), 3, 1, :discard),
        start <= @opening_ms,
        start - before >= @gap_ms,
        following - finish >= @gap_ms,
        String.valid?(text),
        card = String.trim(text),
        not String.contains?(card, "\n"),
        Regex.match?(~r/\p{Lu}/u, card),
        String.upcase(card) == card,
        do: card
  end

  defp another_episode?(episode, card, language) do
    with expected when expected not in [nil, ""] <- title(episode, language),
         false <- expected == card,
         [match] <-
           Enum.filter(
             Catalog.episode_titles(episode.season.series_id),
             &(title(&1, language) == card)
           ) do
      match.id != episode.id
    else
      _ambiguous -> false
    end
  end

  defp title(episode, language) do
    value =
      if language == Locales.canonical(),
        do: episode.title,
        else: get_in(episode.localizations, [language, "title"])

    if is_binary(value), do: TitleAlias.normalize(value)
  end
end
