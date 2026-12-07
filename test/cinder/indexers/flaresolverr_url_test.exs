defmodule Cinder.Indexers.FlareSolverrUrlTest do
  # The one FlareSolverr URL setting (#1682): `flaresolverr_url`, saved only through
  # `Cinder.Indexers.FlareSolverrUrl.put/1`, which checks it as a base URL is checked.
  #
  # Not async: a settings save re-applies the global env.
  use Cinder.DataCase, async: false

  alias Cinder.Indexers.FlareSolverrUrl

  test "a value that is not text is refused" do
    assert FlareSolverrUrl.put(nil) == {:error, :invalid_url}
    assert FlareSolverrUrl.put(8191) == {:error, :invalid_url}
  end
end
