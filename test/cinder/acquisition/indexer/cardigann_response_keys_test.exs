defmodule Cinder.Acquisition.Indexer.CardigannResponseKeysTest do
  # The search response keys of #1679 (`preprocessingfilters`, field `remove`, `dateheaders` and
  # selectors that read `.Result`), through the real
  # `Cinder.Acquisition.IndexerSource.Native` and parser worker, on Nyaa-shaped definitions and
  # pages written for Cinder (`Cinder.CardigannFixtures`), behind the `Cinder.CardigannStub` plug.
  #
  # Not async: Native's clock is Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures

  alias Cinder.Acquisition.Indexer.Cardigann.{Rows, Template}
  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.{ConfigCase, TelemetryHelpers}
  alias Cinder.Indexers.ParserWorker

  @now ~U[2026-11-26 12:00:00Z]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp outcomes(%Report{indexers: indexers}),
    do: Map.new(indexers, fn {{"native", id}, %{outcome: outcome}} -> {id, outcome} end)

  defp search_answer({:ok, rows, report}), do: {rows, outcomes(report)}
  defp search_answer({:error, {:no_indexer_answered, report}}), do: {[], outcomes(report)}

  defp frieren(n) do
    for i <- 1..n//1 do
      %{
        id: i,
        title: "[Group] Frieren - 0#{i} [1080p]",
        magnet: "magnet:?xt=urn:btih:#{String.duplicate(Integer.to_string(rem(i, 10)), 40)}",
        size: "1.4 GiB",
        date: "2026-11-25 10:30",
        cat: "1_2"
      }
    end
  end

  defp nyaa!(edit, secrets \\ %{}) do
    [indexer] = setup!([{"nyaa.yml", nyaa_like(edit)}], [{"nyaa.yml", nyaa_base(), secrets}])
    indexer
  end

  defp search, do: Native.search_tv_query("frieren", categories: [5070])

  defp preprocessing(definition, filters),
    do: put_in(definition, ["search", "preprocessingfilters"], filters)

  defp with_apikey(definition) do
    settings =
      definition["settings"] ++
        [%{"name" => "apikey", "type" => "password", "label" => "API key"}]

    Map.put(definition, "settings", settings)
  end

  describe "preprocessingfilters" do
    # One filter on a page under 64 KiB has a budget of (1 + 1) * 64 KiB, 131,072 bytes. The
    # filter repeats each run of 100 `~` in the page's comment, so 4 copies stay under that
    # budget and 5 pass it. 4 copies also pass 64 KiB, the budget of every other chain, and twice
    # the page's own size.
    test "a filter whose output passes the chain's budget fails the indexer with its tag and starts no backoff" do
      tildes = 31_000
      page = nyaa_page(frieren(2)) <> "<!-- " <> String.duplicate("~", tildes) <> " -->"
      assert byte_size(page) < Template.output_cap()
      assert byte_size(page) + 3 * tildes <= 131_072
      assert byte_size(page) + 3 * tildes > 2 * byte_size(page)
      assert byte_size(page) + 4 * tildes > 131_072
      route(%{"nyaa.test" => fn _conn, _query -> page end})

      for {copies, rows, outcome} <- [{4, 2, :asked}, {5, 0, {:failed, :filter_output_cap}}] do
        Repo.delete_all(Cinder.Indexers.ConfiguredIndexer)
        Repo.delete_all(IndexerStatus)
        grow = [%{"name" => "re_replace", "args" => ["(~{100})", String.duplicate("$1", copies)]}]
        indexer = nyaa!(&preprocessing(&1, grow))

        {found, outcomes} = search_answer(search())
        assert {copies, length(found), outcomes} == {copies, rows, %{indexer.id => outcome}}
      end

      # Recorded as a partial page, as a field's limit is, not as a failure.
      [indexer] = Repo.all(Cinder.Indexers.ConfiguredIndexer)
      status = IndexerStatus.read([indexer])[indexer.id]
      assert status.backoff == :none
      assert {status.last_partial, status.last_partial_at} == {:filter_output_cap, @now}
      assert status.last_failure == nil
    end

    # The budget counts the decoded text: under `utf8` each 0xFF byte decodes to U+FFFD, 3 bytes,
    # so the page's text is nearly three times its bytes, past the 2 MiB fetch cap.
    test "a page whose decoded text is past twice its bytes runs its filter and reads its rows" do
      keep = [%{"name" => "re_replace", "args" => ["zz-no-match", ""]}]
      indexer = nyaa!(&preprocessing(&1, keep))
      ff = :binary.copy(<<0xFF>>, 720_000)
      page = nyaa_page(frieren(2)) <> "<!-- " <> ff <> " -->"
      assert byte_size(page) < 2 * 1_048_576
      assert 2 * byte_size(page) < 3 * byte_size(ff)
      route(%{"nyaa.test" => fn _conn, _query -> page end})

      assert {rows, outcomes} = search_answer(search())
      assert {length(rows), outcomes} == {2, %{indexer.id => :asked}}
    end

    # Each run of a scan checks the text's UTF-8 from its offset to the end, so a scan checks at
    # most (64 KiB)², 4,294,967,296 bytes. A page of 65,536 bytes checks at most 65,536 * 65,537
    # / 2 = 2,147,516,416 and reads its rows; one of 96 KiB or one byte over 1 MiB passes the
    # bound.
    @tag timeout: 300_000
    test "a preprocessing re_replace past the checked-bytes bound reads a partial page with no backoff" do
      every = [%{"name" => "re_replace", "args" => ["[\\s\\S]", "$0"]}]
      indexer = nyaa!(&preprocessing(&1, every))
      small = nyaa_page(frieren(2))

      padded = fn size ->
        small <> "<!--" <> String.duplicate("a", size - byte_size(small) - 7) <> "-->"
      end

      for {size, rows, outcome} <- [
            {65_536, 2, :asked},
            {96 * 1024, 0, {:failed, :regex_limit}},
            {1_048_576 + 1, 0, {:failed, :regex_limit}}
          ] do
        Repo.delete_all(IndexerStatus)
        page = padded.(size)
        assert byte_size(page) == size
        route(%{"nyaa.test" => fn _conn, _query -> page end})

        {found, outcomes} = search_answer(search())
        assert {size, length(found), outcomes} == {size, rows, %{indexer.id => outcome}}
      end

      status = IndexerStatus.read([indexer])[indexer.id]
      assert status.backoff == :none
      assert {status.last_partial, status.last_failure} == {:regex_limit, nil}
    end

    test "a filter argument that names a secret setting drops the magnet rows, as a field's does" do
      names = fn template ->
        [%{"name" => "re_replace", "args" => ["zz-no-match", template]}]
      end

      for {template, kept} <- [
            {"{{ if .Config.apikey }}{{ else }}{{ end }}", 0},
            # The control: the same template on `.Keywords` keeps them.
            {"{{ if .Keywords }}{{ else }}{{ end }}", 2}
          ] do
        Repo.delete_all(Cinder.Indexers.ConfiguredIndexer)
        nyaa!(&(&1 |> with_apikey() |> preprocessing(names.(template))), %{"apikey" => "k3y"})
        route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(frieren(2)) end})

        assert {:ok, rows, _report} = search()
        assert length(rows) == kept
      end
    end
  end

  defp page(rows) do
    """
    <!doctype html><html><body><table class="torrent-list"><tbody>
    #{Enum.join(rows, "\n")}
    </tbody></table></body></html>
    """
  end

  # The first three cells of a Nyaa row: category, title, magnet.
  defp head_cells(i) do
    ~s(<td><a href="/?c=1_2">c</a></td><td><a href="/view/#{i}">[Group] Frieren - 0#{i} [1080p]</a></td>) <>
      ~s(<td><a href="magnet:?xt=urn:btih:#{String.duplicate("#{i}", 40)}">m</a></td>)
  end

  describe "dateheaders" do
    defp dated!(optional?, filters? \\ true) do
      # The filters of the Nyaa date field, as a v11 date header block runs `dateparse`.
      header = %{
        "selector" => "td[colspan] > b",
        "optional" => optional?,
        "filters" =>
          if(filters?,
            do: [
              %{"name" => "append", "args" => " -00:00"},
              %{"name" => "dateparse", "args" => "yyyy-MM-dd HH:mm zzz"}
            ],
            else: []
          )
      }

      nyaa!(&put_in(&1, ["search", "rows", "dateheaders"], header))
    end

    defp headed_page do
      page([
        ~s(<tr class="default">#{head_cells(1)}<td>1.0 GiB</td></tr>),
        ~s(<tr class="h"><td colspan="6"><b>2026-11-24 08:00</b></td></tr>),
        ~s(<tr class="default">#{head_cells(2)}<td>2.0 GiB</td></tr>),
        ~s(<tr class="default">#{head_cells(3)}<td>3.0 GiB</td><td>2026-11-25 10:30</td></tr>)
      ])
    end

    test "a row with no date takes its header row's, and a row before any header is dropped" do
      indexer = dated!(false)
      route(%{"nyaa.test" => fn _conn, _query -> headed_page() end})

      assert {:ok, rows, report} = search()
      assert outcomes(report) == %{indexer.id => :asked}

      # Row 1 has no header before it; row 3 keeps its own date.
      assert Enum.map(rows, &{&1.title, &1.published_at}) == [
               {"[Group] Frieren - 02 [1080p]", ~U[2026-11-24 08:00:00Z]},
               {"[Group] Frieren - 03 [1080p]", ~U[2026-11-25 10:30:00Z]}
             ]
    end
  end

  describe "fields with no selector" do
    # Prowlarr's `HandleSelector` reads the row itself for a field with no selector and no
    # `text` (#2164).
    defp fields(definition, rows_selector, fields) do
      definition
      |> put_in(["search", "rows"], %{"selector" => rows_selector})
      |> put_in(["search", "fields"], obj(fields))
    end

    defp hash(i), do: String.pad_leading(Integer.to_string(i), 40, "0")

    defp regexp(pattern), do: %{"filters" => [%{"name" => "regexp", "args" => pattern}]}

    # A page whose rows are torrent objects in a script's JSON, about 1.9 KiB each, which the
    # preprocessing filters turn into `div.torrent` elements, as amigosshare's do.
    defp json_script_page(n) do
      about = String.duplicate("x", 1_750)

      data =
        Enum.map_join(1..n, ",", fn i ->
          ~s({"id":#{i},"name":"[Group] Frieren - #{i} [1080p]","category":"1_2",) <>
            ~s("magnet":"magnet:?xt=urn:btih:#{hash(i)}","size":"1.4 GiB",) <>
            ~s("added":"2026-11-25 10:30","seeders":#{i},"about":"#{about}"})
        end)

      ~s(<!doctype html><html><body><script data-page="app" type="application/json">) <>
        ~s({"props":{"torrents":{"current_page":1,"data":[#{data}],"first_page_url":"/t"}}}) <>
        "</script></body></html>"
    end

    defp json_script_rows(definition) do
      definition
      |> preprocessing([
        %{"name" => "regexp", "args" => ~S|"data":\[(.*)\],"first_page_url"|},
        %{
          "name" => "re_replace",
          "args" => [~S/(\{"id":\d+,.*?\})(?=,\{"id":|$)/, ~S|<div class="torrent">$1</div>|]
        }
      ])
      |> fields("div.torrent", [
        {"category", regexp(~S|"category":"([^"]+)"|)},
        {"title", regexp(~S|"name":"([^"]+)"|)},
        {"_id", regexp(~S|"id":(\d+)|)},
        {"details", %{"text" => "/view/{{ .Result._id }}"}},
        {"magnet", regexp(~S|"magnet":"([^"]+)"|)},
        {"size", regexp(~S|"size":"([^"]+)"|)},
        {"date", regexp(~S|"added":"([^"]+)"|)},
        {"seeders", regexp(~S|"seeders":(\d+)|)}
      ])
    end

    # Seven fields read the row's whole text: read once each, 480 rows of about 1.9 KiB pass
    # the parser worker's 4 MiB answer cap. They share one read, so the page stays under it.
    test "a page whose rows hold JSON text reads every row through fields with no selector" do
      page = json_script_page(480)
      assert byte_size(page) > 480 * 1_900
      assert 7 * byte_size(page) > ParserWorker.max_output_bytes()
      indexer = nyaa!(&json_script_rows/1)
      route(%{"nyaa.test" => fn _conn, _query -> page end})

      {rows, outcomes} = search_answer(search())
      assert {length(rows), outcomes} == {480, %{indexer.id => :asked}}
      row = Enum.find(rows, &(&1.title == "[Group] Frieren - 7 [1080p]"))
      assert row.download_url == "magnet:?xt=urn:btih:#{hash(7)}"
      assert {row.size, row.published_at} == {1_503_238_553, ~U[2026-11-25 10:30:00Z]}
    end

    # `_attr`, `_removed` and `_case` each differ from `_plain` in one input of the worker's
    # read, so a field that shared `_plain`'s read would read the row's whole text, `F1XM` on the
    # first row. `_again` reads as `_plain` does and takes its value. The magnet's `.Result`
    # selector puts the page on the held worker's path, which reads the shared value before its
    # rounds.
    test "fields with no selector share a read only when attribute, remove and case agree" do
      title =
        Enum.map_join(~w(_plain _attr _removed _case _again), "/", &"{{ .Result.#{&1} }}")

      indexer =
        nyaa!(
          &fields(&1, "tr.default", [
            {"_plain", %{}},
            {"_attr", %{"attribute" => "data-x"}},
            {"_removed", %{"remove" => "td.x"}},
            {"_case", %{"case" => obj([{"tr.default", "C"}])}},
            {"_again", %{}},
            {"title", %{"text" => title}},
            {"_k", %{"text" => "m"}},
            {"magnet", %{"selector" => "a[data-k='{{ .Result._k }}']", "attribute" => "href"}},
            {"category", %{"text" => "1_2"}}
          ])
        )

      rows =
        for i <- 1..2 do
          ~s(<tr class="default" data-x="A#{i}"><td>F#{i}</td><td class="x">X</td>) <>
            ~s(<td><a data-k="m" href="magnet:?xt=urn:btih:#{hash(i)}">M</a></td></tr>)
        end

      route(%{"nyaa.test" => fn _conn, _query -> page(rows) end})

      {rows, outcomes} = search_answer(search())
      assert outcomes == %{indexer.id => :asked}

      assert rows |> Enum.map(& &1.title) |> Enum.sort() ==
               ["F1XM/A1/F1M/C/F1XM", "F2XM/A2/F2M/C/F2XM"]
    end
  end

  describe "field remove" do
    test "an XML title reads without the removed element's text" do
      for {remove, title} <- [{"tag", "Dune.2021.2160p-X1"}, {nil, "Dune.2021 NEW.2160p-X1"}] do
        Repo.delete_all(Cinder.Indexers.ConfiguredIndexer)

        definition =
          rss_like(fn definition ->
            update_in(definition, ["search", "fields"], fn %{values: values} ->
              field =
                if remove,
                  do: %{"selector" => "title", "remove" => remove},
                  else: %{"selector" => "title"}

              obj(List.keyreplace(values, "title", 0, {"title", field}))
            end)
          end)

        setup!([{"rss.yml", definition}], [{"rss.yml", rss_base(), %{}}])
        item = %{title: "Dune.2021<tag> NEW</tag>.2160p-X1", id: 1, size: 4_000, category: 2000}

        route(%{
          "rss.test" => fn _conn, _query -> {200, "application/rss+xml", rss_page([item])} end
        })

        assert {:ok, [row], _report} = Native.search_movie_query("dune", [])
        assert row.title == title
      end
    end
  end

  describe "the parser worker's input" do
    # docs/agents/architecture.md "The parser worker is not a security boundary": no secret goes
    # into the worker's input, unless the site's page already holds it.
    @secret "k3y-0f-the-t3st"

    defp secret_field(definition) do
      update_in(definition, ["search", "fields"], fn %{values: values} ->
        selector = "td[title='{{ .Config.apikey }}']"
        obj(values ++ [{"_probe", %{"selector" => selector, "optional" => true}}])
      end)
    end

    test "a page that holds one secret does not let another into the input" do
      passkey = "pa55-w0rd-unr3lated"

      two_secrets = fn definition ->
        definition
        |> with_apikey()
        |> Map.update!("settings", &(&1 ++ [%{"name" => "passkey", "type" => "password"}]))
        |> secret_field()
      end

      indexer = nyaa!(two_secrets, %{"apikey" => @secret, "passkey" => passkey})
      # The page holds the passkey, as a tracker's download links do; the selector renders the
      # API key, which the page does not hold.
      paged = nyaa_page(frieren(2)) <> "<!-- #{passkey} -->"
      route(%{"nyaa.test" => fn _conn, _query -> paged end})

      assert {[], outcomes} = search_answer(search())
      assert outcomes == %{indexer.id => {:failed, :definition_error}}
    end
  end

  describe "selectors that read .Result" do
    # A size whose selector is the text the row's `_sel` cell holds.
    defp page_selected(definition) do
      update_in(definition, ["search", "fields"], fn %{values: values} ->
        {before, [{"size", _size} | rest]} = Enum.split_while(values, &(elem(&1, 0) != "size"))
        sel = {"_sel", %{"selector" => "td.sel"}}
        obj(before ++ [sel, {"size", %{"selector" => "{{ .Result._sel }}"}}] ++ rest)
      end)
    end

    defp selected_rows(selectors) do
      selectors
      |> Enum.with_index(1)
      |> Enum.map(fn {selector, i} ->
        hash = String.pad_leading(Integer.to_string(i), 40, "0")

        ~s(<tr class="default"><td><a href="/?c=1_2">c</a></td><td><a href="/view/#{i}">Frieren #{i}</a></td>) <>
          ~s(<td><a href="magnet:?xt=urn:btih:#{hash}">m</a></td><td class="sel">#{selector}</td>) <>
          ~s(<td class="s#{i}">#{i}.0 GiB</td></tr>)
      end)
      |> page()
    end

    # A wrapper in place of `erl` that logs each worker start and a copy of the worker's input,
    # then becomes the real `erl`, which reads that input through a FIFO.
    defp recording_erl!(tmp) do
      path = Path.join(tmp, "erl")

      File.write!(path, """
      #!/bin/sh
      echo $$ >> "$0.starts"
      mkfifo "$0.fifo.$$"
      exec 4<&0
      tee -a "$0.input" <&4 > "$0.fifo.$$" 3>&- 4<&- &
      exec #{ParserWorker.erl_path()} "$@" < "$0.fifo.$$" 4<&-
      """)

      File.chmod!(path, 0o755)
      ConfigCase.put_env(:parser_worker_erl, path)
      path
    end

    @tag :tmp_dir
    test "a page with a .Result selector starts one worker, which gets the page text once", %{
      tmp_dir: tmp
    } do
      nyaa!(&page_selected/1)
      erl = recording_erl!(tmp)
      page = selected_rows(["td.s1", "td.s2"])
      route(%{"nyaa.test" => fn _conn, _query -> page end})

      {result, events} = TelemetryHelpers.capture([:cinder, :cardigann, :parse], &search/0)

      assert {:ok, rows, _report} = result
      assert rows |> Enum.map(& &1.size) |> Enum.sort() == [1_073_741_824, 2_147_483_648]
      assert length(events) == 1
      assert erl |> Kernel.<>(".starts") |> File.read!() |> String.split() |> length() == 1

      input = File.read!(erl <> ".input")
      assert length(:binary.matches(input, "Frieren 2</a>")) == 1
    end

    # One read of the process's state, with no wait: `Rows.read` closes its worker before it
    # returns, while a worker left to its holder's own cleanup can still run here.
    defp running?(pid) do
      case File.read("/proc/#{pid}/stat") do
        {:ok, stat} ->
          [state | _fields] = stat |> String.split(")") |> List.last() |> String.split()
          state not in ["Z", "X"]

        {:error, _reason} ->
          false
      end
    end

    @tag :tmp_dir
    test "a round selector that renders a secret fails the indexer and never reaches the worker",
         %{tmp_dir: tmp} do
      secret_round = fn definition ->
        definition
        |> with_apikey()
        |> page_selected()
        |> update_in(["search", "fields"], fn %{values: values} ->
          size = %{"selector" => "{{ .Result._sel }}:not([title='{{ .Config.apikey }}'])"}
          obj(List.keyreplace(values, "size", 0, {"size", size}))
        end)
      end

      indexer = nyaa!(secret_round, %{"apikey" => @secret})
      erl = recording_erl!(tmp)
      route(%{"nyaa.test" => fn _conn, _query -> selected_rows([".s1", ".s2"]) end})

      assert {[], outcomes} = search_answer(search())
      assert outcomes == %{indexer.id => {:failed, :definition_error}}
      assert [pid] = erl |> Kernel.<>(".starts") |> File.read!() |> String.split()
      refute running?(String.to_integer(pid))
      refute File.read!(erl <> ".input") =~ @secret
    end

    test "64 distinct renderings of one selector run, 65 fail the indexer" do
      cap = Rows.max_result_selectors()
      assert cap == 64
      indexer = nyaa!(&page_selected/1)

      route(%{
        "nyaa.test" => fn _conn, _query -> selected_rows(for i <- 1..cap, do: "td.s#{i}") end
      })

      assert {:ok, rows, _report} = search()
      assert length(rows) == cap

      route(%{
        "nyaa.test" => fn _conn, _query ->
          selected_rows(for i <- 1..(cap + 1), do: "td.s#{i}")
        end
      })

      assert {[], outcomes} = search_answer(search())
      assert outcomes == %{indexer.id => {:failed, :definition_error}}
    end
  end
end
