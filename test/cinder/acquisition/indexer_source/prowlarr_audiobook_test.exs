defmodule Cinder.Acquisition.IndexerSource.ProwlarrAudiobookTest do
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.IndexerSource.Prowlarr

  test "audiobook_category/0 is the Audio/Audiobook category, distinct from the e-book one" do
    assert Prowlarr.audiobook_category() == 3030
    assert Prowlarr.audiobook_category() != Prowlarr.ebook_category()
  end
end
