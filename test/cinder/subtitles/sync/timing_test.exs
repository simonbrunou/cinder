defmodule Cinder.Subtitles.Sync.TimingTest do
  use ExUnit.Case, async: true

  alias Cinder.Subtitles.Sync.Timing

  test "preserves a UTF-8 BOM while retiming" do
    source = <<0xEF, 0xBB, 0xBF, "1\n00:00:01,000 --> 00:00:02,000\nOne\n">>
    assert {:ok, <<0xEF, 0xBB, 0xBF, output::binary>>} = Timing.retime(source, ".srt", 1_000, 1.0)
    assert output =~ "00:00:02,000 --> 00:00:03,000"
  end

  test "retimes VTT while preserving its millisecond timestamp spelling" do
    source = "WEBVTT\n\n00:01.000 --> 00:02.000\nOne\n\n00:03.000 --> 00:04.000\nTwo\n"

    assert {:ok, output} = Timing.retime(source, ".vtt", 1_000, 2.0)
    assert output =~ "00:03.000 --> 00:05.000"
    assert output =~ "00:07.000 --> 00:09.000"
  end

  test "MicroDVD requires a finite positive FPS header" do
    for source <- [
          "{25}{50}Headerless\n",
          "{1}{1}0\n{25}{50}Zero\n",
          "{1}{1}-25\n{25}{50}Negative\n",
          "{1}{1}not-fps\n{25}{50}Invalid\n",
          "{1}{1}1e999\n{25}{50}Infinite\n"
        ] do
      assert Timing.retime(source, ".sub", 1_000, 1.0) == {:error, :invalid_subtitle}
    end

    assert {:ok, "{1}{1}23.976\n{48}{72}Valid\n"} =
             Timing.retime("{1}{1}23.976\n{24}{48}Valid\n", ".sub", 1_000, 1.0)
  end

  test "anchors derive the same affine map used by direct controls" do
    assert Timing.from_anchors([{1_000, 2_000}]) == {:ok, {1_000, 1.0}}
    assert Timing.from_anchors([{1_000, 2_000}, {3_000, 6_000}]) == {:ok, {0, 2.0}}
    assert Timing.from_anchors([{1_000, 2_000}, {1_000, 3_000}]) == {:error, :invalid_anchors}
  end

  test "retimes cue fields without changing timestamp-shaped dialogue text" do
    srt =
      "1\n00:00:01,000 --> 00:00:02,000\nDisplay 00:00:03,000 --> 00:00:04,000 here\n\n"

    assert {:ok, output} = Timing.retime(srt, ".srt", 1_000, 1.0)
    assert output =~ "00:00:02,000 --> 00:00:03,000"
    assert output =~ "Display 00:00:03,000 --> 00:00:04,000 here"

    vtt = "WEBVTT\n\n00:01.000 --> 00:02.000\nDisplay 00:03.000 --> 00:04.000 here\n"
    assert {:ok, output} = Timing.retime(vtt, ".vtt", 1_000, 1.0)
    assert output =~ "00:02.000 --> 00:03.000"
    assert output =~ "Display 00:03.000 --> 00:04.000 here"

    ass =
      "[Events]\n" <>
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n" <>
        "Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,At 1:23:45.67\n"

    assert {:ok, output} = Timing.retime(ass, ".ass", 1_000, 1.0)
    assert output =~ "Dialogue: 0,0:00:02.00,0:00:03.00"
    assert output =~ "At 1:23:45.67"

    sub = "[00:00:01.00][00:00:02.00]At 12:34:56.78\n"
    assert {:ok, output} = Timing.retime(sub, ".sub", 1_000, 1.0)
    assert output == "[00:00:02.00][00:00:03.00]At 12:34:56.78\n"
  end

  test "rejects adjustments whose generated timestamps exceed format bounds" do
    invalid = [
      {".srt", "1\n99:59:58,000 --> 99:59:59,000\nOne\n", 86_400_000, 1.0},
      {".ass", ass_source("167:59:58.00", "167:59:59.00"), 86_400_000, 1.0},
      {".sub", "{1}{1}1000\n{604799999}{604800000}One\n", 0, 10.0}
    ]

    for {extension, source, offset, rate} <- invalid do
      assert {:error, :invalid_subtitle} = Timing.retime(source, extension, offset, rate)
    end
  end

  test "rejects a document containing any malformed structural cue row" do
    malformed = [
      {".srt", "1\n00:00:01,000 --> 00:00:02,000\nOne\n\n2\nbad --> 00:00:04,000\nTwo\n"},
      {".vtt", "WEBVTT\n\n00:01.000 --> 00:02.000\nOne\n\nbad --> 00:04.000\nTwo\n"},
      {".ass", ass_source("0:00:01.00", "0:00:02.00") <> "Dialogue: bad,row\n"},
      {".sub", "[00:00:01.00][00:00:02.00]One\n[bad][00:00:04.00]Two\n"},
      {".sub", "{1}{1}25.0\n{25}{50}One\n{bad}{75}Two\n"}
    ]

    for {extension, source} <- malformed do
      assert {:error, :invalid_subtitle} = Timing.retime(source, extension, 1_000, 1.0)
    end
  end

  test "rejects otherwise valid documents containing out-of-grammar rows or blocks" do
    malformed = [
      {".srt", "1\n00:00:01,000 --> 00:00:02,000\nOne\n\nGARBAGE\n"},
      {".vtt", "WEBVTT\n\n00:01.000 --> 00:02.000\nOne\n\nGARBAGE\n"},
      {".ass", ass_source("0:00:01.00", "0:00:02.00") <> "GARBAGE\n"},
      {".sub", "GARBAGE\n[00:00:01.00][00:00:02.00]One\n"},
      {".sub", "{1}{1}25.0\n{25}{50}One\nGARBAGE\n"}
    ]

    for {extension, source} <- malformed do
      assert {:error, :invalid_subtitle} = Timing.retime(source, extension, 0, 1.0)
    end
  end

  defp ass_source(start_time, end_time) do
    "[Events]\n" <>
      "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n" <>
      "Dialogue: 0,#{start_time},#{end_time},Default,,0,0,0,,One\n"
  end
end
