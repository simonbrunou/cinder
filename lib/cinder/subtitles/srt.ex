defmodule Cinder.Subtitles.Srt do
  @moduledoc false

  @type cue :: %{prefix: binary(), dialogue: binary(), separator: binary()}
  @type t :: %__MODULE__{bom: binary(), cues: [cue()]}

  defstruct bom: "", cues: []

  @bom <<0xEF, 0xBB, 0xBF>>
  @cue_separator ~r/\A(.*?)((?:\r?\n){2,}|\z)/s
  @cue ~r/\A(?<prefix>\d+(?:\r?\n)[^\r\n]*-->[^\r\n]*(?:\r?\n))(?<dialogue>[^\r\n]+(?:\r?\n[^\r\n]+)*)(?<ending>\r?\n)?\z/

  # A default track this rejects is never extracted again for its file
  # (`Cinder.Subtitles.TrackRejection`): accepting more here means deleting the `:srt` rejections.
  @spec parse(binary()) :: {:ok, t()} | {:error, :invalid_srt}
  def parse(@bom <> srt), do: parse_cues(srt, [], @bom)
  def parse(srt) when is_binary(srt), do: parse_cues(srt, [], "")

  @spec dialogue(t()) :: [String.t()]
  def dialogue(%__MODULE__{cues: cues}), do: Enum.map(cues, & &1.dialogue)

  @doc """
  The SRT without its cues that are only an ASS vector drawing (`drawing?/1`). The cues kept keep
  their numbers, so the numbering can have gaps (#2233).
  """
  @spec without_drawings(t()) :: t()
  def without_drawings(%__MODULE__{cues: cues} = srt),
    do: %{srt | cues: Enum.reject(cues, &drawing?(&1.dialogue))}

  # Both patterns run in linear time. A `{...}` tag ends at the first `}`, whatever other `{` it
  # holds. The `\z` branch takes an unclosed `{` with the rest of the text, which `untag/1` keeps.
  # In the drawing, every token is possessive and a number never matches a command letter, so the
  # match gives back no number it took. A pattern whose number tokens overlap raised
  # `Regex.SystemLimitError` on a 62-number drawing followed by a word (#2233).
  @tags ~r/\{[^}]*+(?:\}|\z)|<[^<>]*+>/
  # The move and its pair, more numbers, the next command, then commands and numbers. A number may
  # drop its leading zero and may have an exponent.
  @number "-?+(?:\\d++(?:[.,]\\d++)?+|[.,]\\d++)(?:[eE][+-]?+\\d++)?+"
  @drawing Regex.compile!(
             "\\A[mn]\\s++#{@number}\\s++#{@number}(?:\\s++#{@number})*+" <>
               "\\s++[mnlbspc](?:\\s++(?:[mnlbspc]|#{@number}))*+\\z"
           )

  @doc """
  Whether a cue's text, once its `{...}` and `<...>` tags are gone, is only an ASS vector drawing:
  `m` or `n` and a coordinate pair, at least one more drawing command, and nothing but drawing
  commands and numbers. ffmpeg's SRT encoder writes a drawing this way once it drops its `\\p` tag
  (#2233). Dialogue glued to the drawing, as in `m 0 0 m 100 100ko`, makes no drawing.
  """
  @spec drawing?(String.t()) :: boolean()
  def drawing?(dialogue) do
    text = @tags |> Regex.replace(dialogue, &untag/1) |> String.trim()
    Regex.match?(@drawing, text)
  end

  defp untag("{" <> _ = tag), do: if(String.ends_with?(tag, "}"), do: "", else: tag)
  defp untag(_html_tag), do: ""

  @spec render(t(), [String.t()]) :: binary() | {:error, :cue_count_mismatch}
  def render(%__MODULE__{bom: bom, cues: cues}, translated_cues) when is_list(translated_cues) do
    if length(cues) == length(translated_cues) do
      bom <>
        Enum.map_join(Enum.zip(cues, translated_cues), fn {cue, translated} ->
          cue.prefix <> translated <> cue.separator
        end)
    else
      {:error, :cue_count_mismatch}
    end
  end

  defp parse_cues("", [], _bom), do: {:error, :invalid_srt}
  defp parse_cues("", cues, bom), do: {:ok, %__MODULE__{bom: bom, cues: Enum.reverse(cues)}}

  defp parse_cues(srt, cues, bom) do
    case Regex.run(@cue_separator, srt) do
      [_, source_cue, separator] ->
        with {:ok, cue} <- parse_cue(source_cue, separator) do
          consumed = byte_size(source_cue) + byte_size(separator)
          rest = binary_part(srt, consumed, byte_size(srt) - consumed)
          parse_cues(rest, [cue | cues], bom)
        end

      _ ->
        {:error, :invalid_srt}
    end
  end

  defp parse_cue(source_cue, separator) do
    case Regex.named_captures(@cue, source_cue) do
      %{"prefix" => prefix, "dialogue" => dialogue, "ending" => ending} ->
        {:ok, %{prefix: prefix, dialogue: dialogue, separator: ending <> separator}}

      _ ->
        {:error, :invalid_srt}
    end
  end
end
