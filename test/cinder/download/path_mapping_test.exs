defmodule Cinder.Download.PathMappingTest do
  use ExUnit.Case, async: true

  alias Cinder.Download.PathMapping

  test "passes a non-matching path through unchanged" do
    path = "/other/Movie.mkv"
    assert PathMapping.translate(path, "/downloads", "/media/downloads") == path
  end

  test "blank or unset mappings are a no-op" do
    path = "/downloads/Movie.mkv"

    assert PathMapping.translate(path, "", "/media/downloads") == path
    assert PathMapping.translate(path, "/downloads", "  ") == path
    assert PathMapping.translate(path, nil, nil) == path
  end
end
