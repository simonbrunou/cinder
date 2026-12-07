defmodule Cinder.Acquisition.Indexer.Cardigann.JarTest do
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.Jar

  @site URI.parse("https://site.test/browse")
  @hosts MapSet.new(["site.test"])

  defp response(set_cookies) do
    Enum.reduce(set_cookies, %Req.Response{status: 200}, fn cookie, response ->
      Req.Response.put_header(response, "set-cookie", cookie)
    end)
  end

  test "a credential host's Set-Cookie goes back to its own origin only" do
    jar = Jar.keep(Jar.new(), @site, response(["sid=1; path=/"]), @hosts)

    assert Jar.header(jar, URI.parse("https://site.test/other"), @hosts) == [{"cookie", "sid=1"}]
    assert Jar.header(jar, URI.parse("http://site.test/"), @hosts) == []
    assert Jar.header(jar, URI.parse("https://site.test:8443/"), @hosts) == []
  end

  test "another host's Set-Cookie is dropped" do
    jar = Jar.keep(Jar.new(), URI.parse("https://other.test/"), response(["evil=1"]), @hosts)
    assert Jar.empty?(jar)
  end

  test "a stored cookie of a host that is no longer a credential host is not sent" do
    jar = Jar.put_string(Jar.new(), @site, "sid=1")
    assert Jar.header(jar, @site, MapSet.new(["elsewhere.test"])) == []
  end

  test "the stored list reads back, and anything else reads :error" do
    jar = Jar.put_string(Jar.put_fixed(Jar.new(), "f=0"), @site, "a=1; b=2")

    assert Jar.to_list(jar) == [
             ["f", "0"],
             ["https", "site.test", 443, "a", "1"],
             ["https", "site.test", 443, "b", "2"]
           ]

    assert {:ok, ^jar} = jar |> Jar.to_list() |> Jar.from_list()
    assert Jar.from_list([["https", "site.test", "443", "a", "1"]]) == :error
    assert Jar.from_list(%{}) == :error
  end
end
