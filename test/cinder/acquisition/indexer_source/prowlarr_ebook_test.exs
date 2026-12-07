defmodule Cinder.Acquisition.IndexerSource.ProwlarrEbookTest do
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.IndexerSource.Prowlarr

  test "braces in an author or title are stripped so a token cannot be truncated" do
    Req.Test.stub(Cinder.ProwlarrStub, fn conn ->
      assert conn.params["query"] == "{Author:Evil} {Title:Title Genre:horror}"

      Req.Test.json(conn, [])
    end)

    assert {:ok, []} = Prowlarr.search_ebook("Evil}", "Title {Genre:horror}", [])
  end
end
