defmodule Cinder.Acquisition.Indexer.Newznab.ItemsTest do
  # The rows a Newznab or Torznab answer's items give (#1653, #1618 points 6 and 7, #1621 point 3
  # and its amendment point 4). The element names follow Prowlarr's `NewznabRssParser`,
  # `TorznabRssParser` and `RssParser` (`b0b5774`): `enclosure` with `url`, `type` and `length`,
  # `newznab:attr` or `torznab:attr` with `name` and `value`, `title` and `pubDate`.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Newznab.{Items, XML}
  alias Cinder.Indexers.ConfiguredIndexer

  @torrent_type "application/x-bittorrent"
  @nzb_type "application/x-nzb"

  defp indexer(type, base_url), do: %ConfiguredIndexer{type: type, base_url: base_url}

  defp items(xml) do
    {:ok, {"rss", _, _} = rss} =
      XML.parse(
        ~s(<rss xmlns:newznab="http://www.newznab.com/DTD/2010/feeds/attributes/" ) <>
          ~s(xmlns:torznab="http://torznab.com/schemas/2015/feed"><channel>#{xml}</channel></rss>)
      )

    for {"item", _, _} = item <- XML.elements(XML.child(rss, "channel")), do: item
  end

  defp rows(type, xml, base_url \\ "https://indexer.example/prowlarr/1"),
    do: Items.rows(items(xml), indexer(type, base_url))

  defp enclosure(url, type), do: ~s(<enclosure url="#{url}" type="#{type}" length="7"/>)

  defp attr(prefix \\ "newznab", name, value),
    do: ~s(<#{prefix}:attr name="#{name}" value="#{value}"/>)

  defp item(title, body), do: "<item><title>#{title}</title>#{body}</item>"

  defp nzb_item(title, url \\ "https://indexer.example/get/1.nzb"),
    do: item(title, enclosure(url, @nzb_type))

  describe "rows/2 required fields" do
    test "a blank or missing title drops the row" do
      for title <- ["", "   ", "\n\t"] do
        assert {title, rows(:newznab, nzb_item(title))} == {title, []}
      end

      assert rows(
               :newznab,
               "<item>#{enclosure("https://indexer.example/x.nzb", @nzb_type)}</item>"
             ) ==
               []
    end

    test "an item with no link drops the row" do
      for body <- [
            "",
            ~s(<enclosure type="#{@nzb_type}"/>),
            enclosure("", @nzb_type),
            enclosure("ftp://indexer.example/1.nzb", @nzb_type),
            enclosure("/relative/1.nzb", @nzb_type),
            ~s(<link>https://indexer.example/1.nzb</link>)
          ] do
        assert {body, rows(:newznab, item("Name", body))} == {body, []}
      end
    end
  end

  describe "rows/2 link order" do
    test "a Torznab item with only a magnet takes the magnet, from magneturl or an enclosure" do
      magnet = "magnet:?xt=urn:btih:abc&amp;dn=Name"

      assert [%{download_url: "magnet:?xt=urn:btih:abc&dn=Name", download_url_origin: nil}] =
               rows(:torznab, item("Name", attr("torznab", "magneturl", magnet)))

      assert [%{download_url: "magnet:?xt=urn:btih:abc&dn=Name", download_url_origin: nil}] =
               rows(:torznab, item("Name", enclosure(magnet, @torrent_type)))
    end

    test "a link the indexer's protocol cannot carry is skipped, so it never hides the NZB link" do
      # #1621 point 3: a magnet is refused for Usenet. A Usenet row reads only the NZB link.
      xml =
        item(
          "Name",
          enclosure("https://indexer.example/t/1.torrent", @torrent_type) <>
            attr("magneturl", "magnet:?xt=urn:btih:abc") <>
            enclosure("https://indexer.example/get/1.nzb", @nzb_type)
        )

      assert [%{download_url: "https://indexer.example/get/1.nzb", protocol: :usenet}] =
               rows(:newznab, xml)

      assert rows(:newznab, item("Name", attr("magneturl", "magnet:?xt=urn:btih:abc"))) == []

      assert rows(:torznab, nzb_item("Name")) == []
    end

    test "an enclosure that is not http(s) or a magnet never hides a usable one" do
      xml =
        item(
          "Name",
          enclosure("not a url", @torrent_type) <>
            ~s(<enclosure url="https://indexer.example/cover.jpg" type="image/jpeg"/>) <>
            enclosure("https://indexer.example/t/1.torrent", @torrent_type)
        )

      assert [%{download_url: "https://indexer.example/t/1.torrent"}] = rows(:torznab, xml)
    end
  end

  describe "rows/2 optional fields" do
    test "a publication time reads RFC 822 dates with a zone name or a numeric offset" do
      for {text, expected} <- [
            {"Wed, 25 Nov 2026 10:30:00 GMT", ~U[2026-11-25 10:30:00Z]},
            {"25 Nov 2026 10:30:00 -0500", ~U[2026-11-25 15:30:00Z]},
            {"Wed, 5 Nov 2026 10:30 +0000", ~U[2026-11-05 10:30:00Z]},
            {"Wed, 25 Nov 2026 10:30:00 UTC", ~U[2026-11-25 10:30:00Z]},
            {"Wed, 31 Feb 2026 10:30:00 GMT", nil},
            {"Wed, 25 Nov 2026 25:30:00 GMT", nil},
            {"Wed, 25 Nov 2026 10:30:00 EST", nil},
            {"2026-11-25T10:30:00Z", nil}
          ] do
        xml =
          item(
            "N",
            ~s(<enclosure url="https://indexer.example/1.nzb"/><pubDate>#{text}</pubDate>)
          )

        assert {^text, [%{published_at: ^expected}]} = {text, rows(:newznab, xml)}
      end
    end
  end
end
