defmodule Cinder.Acquisition.Indexer.Cardigann.FetchTest do
  # The pinned certificates `Fetch` hands `Cinder.HTTPPolicy.PinnedAdapter` (#1678).
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.Fetch

  @sha :crypto.hash(:sha, "a certificate")
  @hex Base.encode16(@sha)

  describe "certificate_pins/2" do
    test "reads each entry's hex digits in either case, for the base URL host" do
      mixed = String.downcase(binary_part(@hex, 0, 20)) <> binary_part(@hex, 20, 20)

      for hex <- [@hex, String.downcase(@hex), mixed] do
        assert Fetch.certificate_pins(%{certificates: [hex]}, "https://Site.test/") ==
                 {"Site.test", [@sha]}
      end
    end

    test "is nil with no certificates or a base URL with no host" do
      assert Fetch.certificate_pins(%{certificates: []}, "https://site.test/") == nil
      assert Fetch.certificate_pins(%{certificates: nil}, "https://site.test/") == nil
      assert Fetch.certificate_pins(%{}, "https://site.test/") == nil
      assert Fetch.certificate_pins(%{certificates: [@hex]}, nil) == nil
      assert Fetch.certificate_pins(%{certificates: [@hex]}, "site.test") == nil
    end
  end
end
