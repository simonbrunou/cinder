defmodule Cinder.Subtitles.Sync.TimingRulesTest do
  use ExUnit.Case, async: true

  alias Cinder.Subtitles.Sync.TimingRules

  # 24000/1001 fps: one frame is 41.7 ms, two frames 83 ms, half a second (12 frames) 500 ms,
  # 20 frames 834 ms.
  @fps 24_000 / 1001

  defp srt(cues) do
    cues
    |> Enum.with_index(1)
    |> Enum.map_join(fn {{start_ms, finish_ms, text}, n} ->
      "#{n}\n#{ts(start_ms)} --> #{ts(finish_ms)}\n#{text}\n\n"
    end)
  end

  defp ts(ms),
    do:
      :io_lib.format("~2..0B:~2..0B:~2..0B,~3..0B", [
        div(ms, 3_600_000),
        rem(div(ms, 60_000), 60),
        rem(div(ms, 1000), 60),
        rem(ms, 1000)
      ])
      |> IO.iodata_to_binary()

  test "rewrite/3 changes only cue timings, keeping a BOM, CRLF and the text" do
    crlf = &String.replace(&1, "\n", "\r\n")

    source =
      <<0xEF, 0xBB, 0xBF>> <>
        crlf.(srt([{1_000, 2_000, "One"}, {2_200, 3_100, "At 00:00:09,000"}]))

    assert TimingRules.rewrite(source, ".srt", frame_rate: @fps) ==
             {:ok,
              <<0xEF, 0xBB, 0xBF>> <>
                crlf.(srt([{1_000, 2_117, "One"}, {2_200, 3_100, "At 00:00:09,000"}]))}
  end
end
