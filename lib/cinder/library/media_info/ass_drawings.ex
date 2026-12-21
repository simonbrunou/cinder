defmodule Cinder.Library.MediaInfo.AssDrawings do
  @moduledoc """
  Removes the vector drawings from the `Dialogue:` events of an ASS file that ffmpeg wrote (#2233).

  An override tag `\\p` with a number above 0 starts drawing mode, and `\\p0` ends it. The text
  between them, or between the tag and the end of the event, is drawing commands
  (`m 0 0 l 100 0 ...`), not dialogue. ffmpeg's SRT encoder drops the tag and keeps those commands
  as cue text, so `Cinder.Library.MediaInfo.Ffprobe.extract_subtitle/2` removes them from the ASS
  copy of the track first.

  Each event starts outside drawing mode. When one override block holds several `\\p` tags, the
  last one wins. `\\pos` and `\\pbo` are other tags. Override blocks stay, so the tags they hold
  still reach the SRT encoder. A line of an event (`\\N` and `\\n` break lines) that held a drawing
  and is left with only tags, `\\h` and whitespace is removed with its break. An event that held a
  drawing and is left with only those is removed whole, so it gives no cue. Every other line of the
  file keeps its bytes.
  """

  # Each event ffmpeg's ASS muxer writes has nine fields before the text: Layer, Start, End, Style,
  # Name, MarginL, MarginR, MarginV and Effect.
  @fields_before_text 9

  # A block runs from its `{` to the first `}`, whatever other `{` it holds. The `\z` branch takes
  # an unclosed `{` with the rest of the text, so the split stays linear; `block?/1` leaves that
  # piece as text.
  @block ~r/\{[^}]*+(?:\}|\z)/
  # A `\p` with no number reads as `\p0`, as libass reads it.
  @drawing_tag ~r/\\p\s*+(-?\d++|(?=[\\}]))/
  @break ~r/\\[Nn]/

  @doc """
  The ASS with its drawings removed, or `:unchanged` when no event holds drawing text.
  """
  @spec strip(binary()) :: {:ok, binary()} | :unchanged
  def strip(ass) when is_binary(ass) do
    {lines, changed?} =
      ass
      |> String.split("\n")
      |> Enum.flat_map_reduce(false, fn line, changed? ->
        case strip_line(line) do
          :unchanged -> {[line], changed?}
          :drop -> {[], true}
          {:ok, stripped} -> {[stripped], true}
        end
      end)

    if changed?, do: {:ok, Enum.join(lines, "\n")}, else: :unchanged
  end

  defp strip_line("Dialogue:" <> rest) do
    {body, ending} = split_ending(rest)

    case String.split(body, ",", parts: @fields_before_text + 1) do
      parts when length(parts) == @fields_before_text + 1 ->
        {fields, [text]} = Enum.split(parts, @fields_before_text)
        strip_text(text, fields, ending)

      _short ->
        :unchanged
    end
  end

  defp strip_line(_line), do: :unchanged

  defp split_ending(rest) do
    if String.ends_with?(rest, "\r"),
      do: {binary_part(rest, 0, byte_size(rest) - 1), "\r"},
      else: {rest, ""}
  end

  defp strip_text(text, fields, ending) do
    lines = text |> pieces() |> lines()

    cond do
      not Enum.any?(lines, &(:drawing in &1)) -> :unchanged
      not Enum.any?(lines, &text?/1) -> :drop
      true -> {:ok, "Dialogue:" <> Enum.join(fields ++ [join(lines)], ",") <> ending}
    end
  end

  # The event's text as `{:block, _}`, `{:text, _}` and `{:break, _}` pieces, with `:drawing` in
  # place of each run of drawing commands.
  defp pieces(text) do
    {pieces, _drawing?} =
      @block
      |> Regex.split(text, include_captures: true, trim: true)
      |> Enum.flat_map_reduce(false, fn piece, drawing? ->
        cond do
          block?(piece) -> {[{:block, piece}], drawing_after(piece, drawing?)}
          drawing? -> {[:drawing], drawing?}
          true -> {text_pieces(piece), drawing?}
        end
      end)

    pieces
  end

  defp text_pieces(text) do
    @break
    |> Regex.split(text, include_captures: true, trim: true)
    |> Enum.map(&if(&1 in ["\\N", "\\n"], do: {:break, &1}, else: {:text, &1}))
  end

  # Each line after the first starts with its break.
  defp lines(pieces) do
    Enum.chunk_while(
      pieces,
      [],
      fn
        {:break, _} = break, line -> {:cont, Enum.reverse(line), [break]}
        piece, line -> {:cont, [piece | line]}
      end,
      &{:cont, Enum.reverse(&1), []}
    )
  end

  # A line that a drawing leaves with no text goes with its break: a blank line inside the cue
  # would make `Cinder.Subtitles.Sync.Timing.validate/2` refuse the whole track. Its blocks stay,
  # since their tags apply to the lines after it.
  defp join(lines) do
    {kept, _any_kept?} =
      Enum.map_reduce(lines, false, fn line, any_kept? ->
        cond do
          :drawing in line and not text?(line) ->
            {for({:block, block} <- line, do: block), any_kept?}

          any_kept? ->
            {for({_kind, piece} <- line, do: piece), true}

          true ->
            {for({kind, piece} when kind != :break <- line, do: piece), true}
        end
      end)

    IO.iodata_to_binary(kept)
  end

  # `String.trim/1` takes Unicode spaces too, as the timing check does when it looks for a cue with
  # no text.
  defp text?(line), do: Enum.any?(line, &visible?/1)

  defp visible?({:text, text}), do: text |> String.replace("\\h", "") |> String.trim() != ""
  defp visible?(_piece), do: false

  defp block?(piece), do: String.starts_with?(piece, "{") and String.ends_with?(piece, "}")

  defp drawing_after(block, drawing?) do
    case Regex.scan(@drawing_tag, block, capture: :all_but_first) do
      [] -> drawing?
      tags -> match?({number, _} when number > 0, tags |> List.last() |> hd() |> Integer.parse())
    end
  end
end
