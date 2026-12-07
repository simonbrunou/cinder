defmodule Cinder.Subtitles.SrtTest do
  use ExUnit.Case, async: true

  alias Cinder.Subtitles.Srt

  test "parse accepts a BOM and render preserves multi-cue CRLF markup and separators" do
    source =
      <<0xEF, 0xBB, 0xBF>> <>
        "1\r\n00:00:01,000 --> 00:00:02,000\r\n<i>Hello</i>\r\n\r\n\r\n" <>
        "2\r\n00:00:03,000 --> 00:00:04,000\r\n<b>Goodbye</b>\r\nAgain\r\n\r\n"

    assert {:ok, srt} = Srt.parse(source)
    assert Srt.dialogue(srt) == ["<i>Hello</i>", "<b>Goodbye</b>\r\nAgain"]

    assert Srt.render(srt, ["<i>Bonjour</i>", "<b>Au revoir</b>\r\nEncore"]) ==
             <<0xEF, 0xBB, 0xBF>> <>
               "1\r\n00:00:01,000 --> 00:00:02,000\r\n<i>Bonjour</i>\r\n\r\n\r\n" <>
               "2\r\n00:00:03,000 --> 00:00:04,000\r\n<b>Au revoir</b>\r\nEncore\r\n\r\n"
  end
end
