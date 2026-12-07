defmodule Cinder.Library.SampleNameTest do
  use ExUnit.Case, async: true

  alias Cinder.Library.SampleName

  test "a token inside a word does not count" do
    refute SampleName.token?("/dl/Frieren.Sampler.mkv")
    refute SampleName.token?("/dl/Show.S01E01.mkv")
  end
end
