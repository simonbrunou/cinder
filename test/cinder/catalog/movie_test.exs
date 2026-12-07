defmodule Cinder.Catalog.MovieTest do
  use Cinder.DataCase, async: true

  alias Cinder.Catalog.Movie

  import Cinder.CatalogFixtures

  test "a standard movie exposes no release policy snapshot by default" do
    assert %Movie{release_policy_snapshot: nil} = movie_fixture()
  end
end
