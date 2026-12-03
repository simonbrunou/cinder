defmodule Cinder.Acquisition.Indexer.Cardigann.XmlRowsTest do
  # `XmlRows.values/4` on a feed that fills the fetch cap, inside the search processes' heap cap
  # (#1870).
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
end
