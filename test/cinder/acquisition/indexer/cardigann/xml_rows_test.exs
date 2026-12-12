defmodule Cinder.Acquisition.Indexer.Cardigann.XmlRowsTest do
  # `XmlRows.values/4` on a feed that fills the fetch cap, inside the search processes' heap cap
  # (#1870), and on a row whose `remove` and `case` field reads its keys on a subtree (#1904).
  use ExUnit.Case, async: true

  import Cinder.CardigannFixtures

  alias Cinder.Acquisition.Indexer.Cardigann.XmlRows
  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Indexers.Definitions.Loader

  # The 2 MiB feed whose 9,132 titles each hold one `<b>x</b>`, read with the rows selector
  # `rss > channel > item` in a process under `Native.max_heap_size/0`, as a search reads it. On
  # 2026-12-03 on the Linux host, `XmlRows` read this feed and the plain one at half that cap in
  # 10 runs of 10 each. Before #1870 `XmlRows` ran Floki, whose `HTMLTree` for the rows selector
  # was killed on this feed at the cap in 2 runs of 2 and read it at 1.25 times the cap.
  test "a 2 MiB feed of 9,132 items reads 1,000 rows under the search heap cap" do
    {:ok, definition} = Loader.load(bytes(rss_like()))
    feed = capped_rss_feed(:bold)
    parent = self()

    pid =
      start_supervised!(
        {Task,
         fn ->
           Process.flag(:max_heap_size, Native.max_heap_size())
           send(parent, {:read, XmlRows.values(feed, definition, %{}, ~U[2026-12-03 12:00:00Z])})
         end},
        id: make_ref()
      )

    # A kill on the cap ends the task with reason `:killed` before it sends its rows.
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 30_000
    assert reason in [:normal, :noproc]
    assert_received {:read, {:ok, rows}}

    assert length(rows) == 1_000

    assert hd(rows) == %{
             "title" => "Dune.2021.x1080p-G1",
             "details" => "https://t/1",
             "download" => "https://t/1.t",
             "size" => "8589934592",
             "date" => "Wed, 25 Nov 2026 10:30:00 +0000",
             "seeders" => "4",
             "category" => nil,
             "free" => nil
           }

    assert List.last(rows)["title"] == "Dune.2021.x1080p-G1000"
  end

  # A field with `remove` and `case` matches its keys on the row's `XmlTree.subtree/3` (#1904),
  # whose root has no parent. A `~` step from the root of a row that is not its parent's first
  # child reads that parent, and a root that kept a parent number raised there.
  test "a remove and case field reads a row after a sibling without raising" do
    field = %{"selector" => "c", "remove" => "i", "case" => obj([{"r ~ z", "1"}, {"b", "2"}])}

    definition =
      rss_like(fn definition ->
        definition
        |> put_in(["search", "rows"], %{"selector" => "r"})
        |> put_in(["search", "fields"], obj([{"title", %{"selector" => "c"}}, {"k", field}]))
      end)

    {:ok, definition} = Loader.load(bytes(definition))
    feed = "<rss><z/><r><c><i>x</i><b>y</b></c></r></rss>"

    assert XmlRows.values(feed, definition, %{}, ~U[2026-12-10 12:00:00Z]) ==
             {:ok, [%{"title" => "xy", "k" => {:case, "b"}}]}
  end

  # Prowlarr's `HandleSelector` reads the row itself for a field with no selector and no `text`
  # (#2164).
  test "a field with no selector reads the row element" do
    fields = [
      {"title", %{"selector" => "c"}},
      {"k", %{}},
      {"ka", %{"attribute" => "id"}},
      {"kr", %{"remove" => "i"}},
      {"kc", %{"case" => obj([{"b", "1"}, {"r", "2"}])}}
    ]

    definition =
      rss_like(fn definition ->
        definition
        |> put_in(["search", "rows"], %{"selector" => "r"})
        |> put_in(["search", "fields"], obj(fields))
      end)

    {:ok, definition} = Loader.load(bytes(definition))
    feed = ~s(<rss><r id="7"><c>xy</c><i>z</i></r></rss>)

    assert XmlRows.values(feed, definition, %{}, ~U[2026-12-12 12:00:00Z]) ==
             {:ok,
              [%{"title" => "xy", "k" => "xyz", "ka" => "7", "kr" => "xy", "kc" => {:case, "r"}}]}
  end
end
