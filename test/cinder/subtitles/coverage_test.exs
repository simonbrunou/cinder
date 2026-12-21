defmodule Cinder.Subtitles.CoverageTest do
  use ExUnit.Case, async: true

  alias Cinder.Subtitles.Coverage

  # `{shape, length in s, episodes, cue spans in s, empty parts}`, a cue every 5 s in each span. The
  # lengths and last cues of the prod rows are the ones #2236 lists.
  @rows [
    {"Charmed S04E01-E02 fr, one episode", 5_183, 2, [{60, 2_578}], [3, 4]},
    {"Charmed S04E01-E02 en, the whole file", 5_183, 2, [{60, 5_100}], []},
    {"Charmed S05E22-E23 fr, one episode past the middle", 5_096, 2, [{60, 2_647}], [4]},
    {"Charmed S05E01-E02 en, a last cue after the end", 5_088, 2, [{60, 5_145}], []},
    {"the second episode, at its place in the file", 5_000, 2, [{2_500, 4_900}], [1, 2]},
    {"five episodes, the whole file", 6_600, 5, [{30, 6_500}], []},
    {"five episodes, the first one", 6_600, 5, [{30, 1_300}], [3, 4, 5, 6, 7, 8, 9, 10]},
    {"five episodes, all but the third", 6_600, 5, [{30, 2_600}, {3_960, 6_500}], [5, 6]},
    {"no cue", 5_000, 2, [], [1, 2, 3, 4]}
  ]

  test "a part of the file is empty when no cue starts in it" do
    for {shape, seconds, episodes, spans, empty} <- @rows do
      cues = for {from, to} <- spans, at <- Enum.to_list(from..to//5) ++ [to], do: cue(at * 1_000)
      assert {shape, Coverage.empty_parts(cues, seconds * 1_000, episodes)} == {shape, empty}
    end
  end

  # Four parts of 1,000 ms.
  test "a cue counts for the part it starts in, and for none from the end of the video on" do
    first_three = [cue(0), cue(1_000), cue(2_000)]

    for {start_ms, empty} <- [{2_999, [4]}, {3_000, []}, {3_999, []}, {4_000, [4]}, {9_000, [4]}] do
      answer = Coverage.empty_parts([cue(start_ms) | first_three], 4_000, 2)
      assert {start_ms, answer} == {start_ms, empty}
    end
  end

  defp cue(start_ms), do: {start_ms, start_ms + 2_000}
end
