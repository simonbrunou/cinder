defmodule Cinder.Download.TorrentTest do
  use ExUnit.Case, async: true

  alias Cinder.Download.Torrent

  # Minimal valid torrent: d 8:announce 11:http://x/an 4:info <infoval> e
  defp torrent(infoval), do: "d8:announce11:http://x/an4:info" <> infoval <> "e"

  test "rejects an unsupported metainfo version" do
    infoval = "d12:meta versioni3e4:name5:M.mkve"
    assert {:error, :bad_torrent} = Torrent.infohash(torrent(infoval))
  end

  test "rejects non-bencode / HTML input" do
    assert {:error, :bad_torrent} = Torrent.infohash("<html>not found</html>")
    assert {:error, :bad_torrent} = Torrent.infohash("")
    # a dict with no info key
    assert {:error, :bad_torrent} = Torrent.infohash("d8:announce3:abce")
    # truncated
    assert {:error, :bad_torrent} = Torrent.infohash("d4:infod6:length")
  end

  test "rejects an oversized byte-string length prefix without CPU amplification" do
    # Counts the parse's work in reductions, which a loaded runner or a wait on the code server
    # does not change, where a wall-clock bound failed on such a runner (#1392). The length guard
    # rejects the prefix after a few digits. Without it, the same parse used over 800 million
    # reductions on the dev host.
    body = "d" <> String.duplicate("9", 500_000)
    {:reductions, before} = Process.info(self(), :reductions)
    result = Torrent.infohash(body)
    {:reductions, after_parse} = Process.info(self(), :reductions)

    assert {:error, :bad_torrent} = result
    used = after_parse - before

    assert used < 10_000,
           "Torrent.infohash/1 used #{used} reductions on a 500,000-digit length prefix"
  end

  describe "nesting depth limit" do
    test "rejects a hostile body of millions of unterminated list openers without recursing" do
      body = "d1:a" <> String.duplicate("l", 5_000_000)
      assert {:error, :bad_torrent} = Torrent.infohash(body)
      assert {:error, :bad_torrent} = Torrent.sanitize_embedded_urls(body, &MapSet.new/1)
      assert Torrent.embedded_urls(body) == []
    end
  end

  # Minimal bencode encoder for building metainfo fixtures without hand-counting byte lengths.
  defp benc(s) when is_binary(s), do: "#{byte_size(s)}:#{s}"
  defp benc(n) when is_integer(n), do: "i#{n}e"
  defp benc(list) when is_list(list), do: "l" <> Enum.map_join(list, &benc/1) <> "e"

  defp torrent_with(fields) do
    info = %{"length" => 1, "name" => "x", "piece length" => 16_384}

    body =
      [{"info", info} | fields]
      |> Enum.map_join(fn {k, v} -> benc(k) <> encode(v) end)

    "d" <> body <> "e"
  end

  defp encode(%{} = map),
    do: "d" <> Enum.map_join(map, fn {k, v} -> benc(k) <> encode(v) end) <> "e"

  defp encode(v), do: benc(v)

  describe "sanitize_embedded_urls/2" do
    test "an all-approved torrent round-trips byte-identically" do
      bytes =
        torrent_with([
          {"announce", "http://tracker.a/ann"},
          {"url-list", "http://seed.a/files/"}
        ])

      assert {:ok, ^bytes} = Torrent.sanitize_embedded_urls(bytes, &MapSet.new/1)
    end

    test "errors on non-torrent input rather than crashing" do
      assert {:error, :bad_torrent} =
               Torrent.sanitize_embedded_urls("<html>nope</html>", &MapSet.new/1)
    end

    test "fails closed: drops unparseable, hostless, userinfo, and wrong-scheme endpoints" do
      bytes =
        torrent_with([
          {"announce", "http://192.168.1.10:8123/x?a=>"},
          {"announce-list",
           [
             ["http://attacker.tld:80?@192.168.1.10:8080/announce", "ftp://good.example/a"],
             ["udp://tracker.example:1337/announce", "http:///nohost", "garbage"]
           ]},
          {"url-list", ["udp://seed.example/x", "https://seed.example/files/"]},
          {"nodes", [["192.168.1.10", 6881]]}
        ])

      {:ok, hash} = Torrent.infohash(bytes)

      assert {:ok, clean} = Torrent.sanitize_embedded_urls(bytes, &MapSet.new/1)

      assert Enum.sort(Torrent.embedded_urls(clean)) ==
               ["https://seed.example/files/", "udp://tracker.example:1337/announce"]

      refute clean =~ "nodes"
      assert Torrent.infohash(clean) == {:ok, hash}
    end
  end

  describe "sanitize_magnet/2" do
    @xt "xt=urn:btih:0123456789abcdef0123456789abcdef01234567"

    test "normalizes keys, drops x.pe and dht, keeps other params" do
      magnet =
        "magnet:?#{@xt}&dn=Movie&TR=#{enc("udp://192.168.1.10:1/a")}&tr.1=#{enc("udp://192.168.1.10:1/b")}" <>
          "&tr.=#{enc("udp://192.168.1.10:1/c")}&TR.=#{enc("udp://192.168.1.10:1/d")}" <>
          "&tr.x=#{enc("udp://192.168.1.10:1/e")}&ws.=#{enc("http://192.168.1.10/f")}" <>
          "&x.pe.1=192.168.1.10:6881&DHT.2=192.168.1.10:6881" <>
          "&x.pe=192.168.1.10:6881&dht=192.168.1.10:6881&tr=#{enc("udp://good.example:1/a")}"

      vet = fn hosts -> MapSet.new(Enum.filter(hosts, &(&1 == "good.example"))) end
      assert {:ok, clean} = Torrent.sanitize_magnet(magnet, vet)

      assert URI.decode_query(URI.parse(clean).query) ==
               %{
                 "xt" => "urn:btih:0123456789abcdef0123456789abcdef01234567",
                 "dn" => "Movie",
                 "tr" => "udp://good.example:1/a"
               }
    end

    @btih "urn:btih:0123456789abcdef0123456789abcdef01234567"

    test "never hands the vetter a host from an endpoint that is not valid UTF-8" do
      good = "udp://good.example:1/a"
      test_pid = self()

      vet = fn hosts ->
        send(test_pid, {:vetted, hosts})
        MapSet.new(hosts)
      end

      for bad <- ["http://\xff.example/announce", "http://ok.example/a\xff"] do
        magnet = "magnet:?#{@xt}&tr=#{enc(bad)}&tr=#{enc(good)}"

        assert {:ok, clean} = Torrent.sanitize_magnet(magnet, vet)
        assert_received {:vetted, ["good.example"]}

        assert Enum.to_list(URI.query_decoder(URI.parse(clean).query)) ==
                 [{"xt", @btih}, {"tr", good}]
      end
    end

    defp enc(s), do: URI.encode_www_form(s)
  end
end
