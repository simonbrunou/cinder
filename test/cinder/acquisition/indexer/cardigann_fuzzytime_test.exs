defmodule Cinder.Acquisition.Indexer.CardigannFuzzytimeTest do
  # The `fuzzytime` filter and the date forms `DotnetDate.from_unknown/2` reads (#1802), through
  # the real `Cinder.Acquisition.IndexerSource.Native` and parser worker, on Nyaa-shaped
  # definitions (`Cinder.CardigannFixtures`) behind the `Cinder.CardigannStub` plug. Each expected
  # time is a row of DotnetDateFromUnknownTest moved to this module's clock.
  #
  # Not async: Native's clock is Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures

  alias Cinder.Acquisition.Indexer.Cardigann
  alias Cinder.Acquisition.Indexer.Cardigann.{DotnetDate, Template}
  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.{CallTrace, ConfigCase}

  # A Thursday.
  @now ~U[2026-11-26 12:00:00Z]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp frieren(dates) do
    for {date, i} <- Enum.with_index(dates, 1) do
      %{
        id: i,
        title: "[Group] Frieren - 0#{i} [1080p]",
        magnet: "magnet:?xt=urn:btih:#{String.duplicate(Integer.to_string(i), 40)}",
        size: "1.4 GiB",
        date: date,
        cat: "1_2"
      }
    end
  end

  # The definition with its `date` field replaced by `fields`.
  defp with_fields(fields) do
    fn definition ->
      update_in(definition, ["search", "fields"], &obj(replace_date(&1.values, fields)))
    end
  end

  defp replace_date(values, fields),
    do:
      Enum.flat_map(values, fn {key, _} = pair -> if key == "date", do: fields, else: [pair] end)

  defp nyaa!(edit) do
    [indexer] = setup!([{"nyaa.yml", nyaa_like(edit)}], [{"nyaa.yml", nyaa_base(), %{}}])
    indexer
  end

  defp dates(page) do
    route(%{"nyaa.test" => fn _conn, _query -> page end})
    assert {:ok, rows, _report} = Native.search_tv_query("frieren", categories: [5070])
    Enum.map(rows, &{&1.title, &1.published_at})
  end

  # Shaped like mikan.yml's date: the fuzzytime field, then a date that falls back without it.
  @fuzzytime_fields [
    {"date_day",
     %{
       "selector" => "td:nth-child(5)",
       "optional" => true,
       "filters" => [%{"name" => "fuzzytime"}]
     }},
    {"date",
     %{
       "text" =>
         "{{ if .Result.date_day }}{{ .Result.date_day }}{{ else }}2026-11-20T08:00:00Z{{ end }}"
     }}
  ]

  test "a date field outside the decided time bound reads nil, and the row stays" do
    nyaa!(with_fields([{"date", %{"selector" => "td:nth-child(5)"}}]))

    assert dates(nyaa_page(frieren(["Today 14:22 +0800", "Today 14:22 +08:00"]))) ==
             [
               {"[Group] Frieren - 01 [1080p]", nil},
               {"[Group] Frieren - 02 [1080p]", ~U[2026-11-26 06:22:00Z]}
             ]
  end

  test "an HTML date field, a date header, an optional fuzzytime field and a JSON ..date read a text one byte past the template output cap as no date, and one at the cap as now" do
    # `now` padded to 65,536 bytes, the cap, which `from_unknown/2` reads as now, and one byte
    # more, which it reads as :error. Past the cap, the HTML `date` field reads nil, the
    # `dateheaders` header drops its undated row, the optional `fuzzytime` field reads nil so its
    # fallback takes the else branch, and a JSON `rows.multiple` page's `..date`, read from each
    # row's parent, reads nil on each row. Each of the four gets its own definition and host, and
    # each row its own title and download link.
    at_cap = "now" <> String.duplicate("x", 65_533)
    over = at_cap <> "x"
    assert byte_size(at_cap) == Template.output_cap()

    nyaa_on = fn host, name, edit ->
      definition = nyaa_like(&(&1 |> Map.put("links", ["https://#{host}/"]) |> edit.()))
      {{name, definition}, {name, "https://#{host}/", %{}}}
    end

    header = %{"selector" => "td[colspan] > b", "optional" => true, "filters" => []}

    multiple = fn definition ->
      rows = %{"selector" => "groups", "attribute" => "torrents", "multiple" => true}

      definition
      |> put_in(["search", "rows"], rows)
      |> update_in(
        ["search", "fields"],
        &obj(replace_date(&1.values, [{"date", %{"selector" => "..date"}}]))
      )
    end

    entries = [
      nyaa_on.(
        "field.test",
        "field.yml",
        with_fields([{"date", %{"selector" => "td:nth-child(5)"}}])
      ),
      nyaa_on.("header.test", "header.yml", fn definition ->
        definition
        |> with_fields([]).()
        |> put_in(["search", "rows", "dateheaders"], header)
      end),
      nyaa_on.("fuzzy.test", "fuzzy.yml", with_fields(@fuzzytime_fields)),
      {{"api.yml", api_like(multiple)}, {"api.yml", api_base(), %{"apikey" => "k3y"}}}
    ]

    setup!(Enum.map(entries, &elem(&1, 0)), Enum.map(entries, &elem(&1, 1)))

    html_row = fn prefix, i, date ->
      ~s(<tr class="default"><td><a href="/?c=1_2">c</a></td>) <>
        ~s(<td><a href="/view/#{i}">[#{prefix}] Frieren - 0#{i} [1080p]</a></td>) <>
        ~s(<td><a href="magnet:?xt=urn:btih:#{prefix}#{String.duplicate("#{i}", 39)}">m</a></td>) <>
        ~s(<td>1.0 GiB</td><td>#{date}</td></tr>)
    end

    html_page = fn prefix, first_header, second_header, first_date, second_date ->
      """
      <!doctype html><html><body><table class="torrent-list"><tbody>
      <tr class="h"><td colspan="6"><b>#{first_header}</b></td></tr>
      #{html_row.(prefix, 1, first_date)}
      <tr class="h"><td colspan="6"><b>#{second_header}</b></td></tr>
      #{html_row.(prefix, 2, second_date)}
      </tbody></table></body></html>
      """
    end

    torrent = fn i ->
      obj([{"name", "[J] Frieren - 0#{i} [1080p]"}, {"download_link", "https://api.test/d/#{i}"}])
    end

    json_page =
      Jason.encode!(
        obj([
          {"groups",
           [
             obj([{"date", at_cap}, {"torrents", [torrent.(1), torrent.(2)]}]),
             obj([{"date", over}, {"torrents", [torrent.(3), torrent.(4)]}])
           ]}
        ])
      )

    route(%{
      "field.test" => fn _conn, _query -> html_page.("F", "", "", at_cap, over) end,
      "header.test" => fn _conn, _query -> html_page.("H", at_cap, over, "", "") end,
      "fuzzy.test" => fn _conn, _query -> html_page.("Z", "", "", at_cap, over) end,
      "api.test" => fn _conn, _query -> {200, "application/json", json_page} end
    })

    assert {:ok, rows, _report} = Native.search_tv_query("frieren", [])

    assert rows |> Enum.map(&{&1.title, &1.published_at}) |> Enum.sort() == [
             {"[F] Frieren - 01 [1080p]", @now},
             {"[F] Frieren - 02 [1080p]", nil},
             {"[H] Frieren - 01 [1080p]", @now},
             {"[J] Frieren - 01 [1080p]", @now},
             {"[J] Frieren - 02 [1080p]", @now},
             {"[J] Frieren - 03 [1080p]", nil},
             {"[J] Frieren - 04 [1080p]", nil},
             {"[Z] Frieren - 01 [1080p]", @now},
             {"[Z] Frieren - 02 [1080p]", ~U[2026-11-20 08:00:00Z]}
           ]
  end

  test "a date header outside the decided time bound drops its rows that have no date" do
    header = %{"selector" => "td[colspan] > b", "optional" => true, "filters" => []}
    nyaa!(&put_in(&1, ["search", "rows", "dateheaders"], header))

    row = fn i, date ->
      ~s(<tr class="default"><td><a href="/?c=1_2">c</a></td>) <>
        ~s(<td><a href="/view/#{i}">[Group] Frieren - 0#{i} [1080p]</a></td>) <>
        ~s(<td><a href="magnet:?xt=urn:btih:#{String.duplicate("#{i}", 40)}">m</a></td>) <>
        ~s(<td>1.0 GiB</td><td>#{date}</td></tr>)
    end

    page = """
    <!doctype html><html><body><table class="torrent-list"><tbody>
    <tr class="h"><td colspan="6"><b>Today 14:22 +0800</b></td></tr>
    #{row.(1, "")}
    #{row.(3, "2026-11-20 08:00")}
    <tr class="h"><td colspan="6"><b>Today 14:22 +08:00</b></td></tr>
    #{row.(2, "")}
    </tbody></table></body></html>
    """

    assert dates(page) == [
             {"[Group] Frieren - 03 [1080p]", ~U[2026-11-20 08:00:00Z]},
             {"[Group] Frieren - 02 [1080p]", ~U[2026-11-26 06:22:00Z]}
           ]
  end

  describe "one page read reads each distinct row date text once (#1984)" do
    # `Cardigann.search/3` runs in the test process here, so the trace sees each
    # `DotnetDate.from_unknown/2` call the page read makes. Native would run it in another
    # process. Each search answers its rows' dates and how many calls each text took.
    defp traced_search(indexer) do
      context = %{deadline_at: System.monotonic_time(:millisecond) + 60_000}
      search = fn -> Cardigann.search(indexer, {:search_tv_query, "frieren", []}, context) end

      {{rows, _outcome}, calls} = CallTrace.calls({DotnetDate, :from_unknown, 2}, search)

      {Enum.map(rows, &{&1.title, &1.published_at}), Enum.frequencies_by(calls, &hd(&1.args))}
    end

    # The API definition on a `rows.multiple` page, its `date` field `..date`, which every
    # torrent reads from its group.
    defp grouped!(date_field) do
      multiple = fn definition ->
        rows = %{"selector" => "groups", "attribute" => "torrents", "multiple" => true}

        definition
        |> put_in(["search", "rows"], rows)
        |> update_in(
          ["search", "fields"],
          &obj(replace_date(&1.values, [{"date", Map.put(date_field, "selector", "..date")}]))
        )
      end

      [indexer] =
        setup!([{"api.yml", api_like(multiple)}], [{"api.yml", api_base(), %{"apikey" => "k3y"}}])

      indexer
    end

    # A JSON page of `groups`, each `{date, first torrent number, torrent count}`.
    defp grouped_page(groups) do
      torrent = fn i ->
        obj([
          {"name", "[J] Frieren - #{i} [1080p]"},
          {"download_link", "https://api.test/d/#{i}"}
        ])
      end

      groups =
        for {date, first, count} <- groups do
          obj([{"date", date}, {"torrents", Enum.map(first..(first + count - 1), torrent)}])
        end

      route(%{
        "api.test" => fn _conn, _query ->
          {200, "application/json", Jason.encode!(obj([{"groups", groups}]))}
        end
      })
    end

    defp grouped_rows(numbers, date),
      do: for(i <- numbers, do: {"[J] Frieren - #{i} [1080p]", date})

    test "a JSON ..date that 50 rows share is read once" do
      indexer = grouped!(%{})
      grouped_page([{"Yesterday 08:00", 1, 50}])

      assert traced_search(indexer) ==
               {grouped_rows(1..50, ~U[2026-11-25 08:00:00Z]), %{"Yesterday 08:00" => 1}}
    end

    test "a fuzzytime filter on a JSON ..date that 50 rows share reads each of its two texts once" do
      indexer = grouped!(%{"filters" => [%{"name" => "fuzzytime"}]})
      grouped_page([{"Yesterday 08:00", 1, 50}])

      assert traced_search(indexer) ==
               {grouped_rows(1..50, ~U[2026-11-25 08:00:00Z]),
                %{"Yesterday 08:00" => 1, "2026-11-25T08:00:00Z" => 1}}
    end

    test "two date texts on one page are each read once, and each row keeps its own date" do
      indexer = grouped!(%{})
      grouped_page([{"Yesterday 08:00", 1, 3}, {"2026-11-20 08:00", 4, 3}])

      assert traced_search(indexer) ==
               {grouped_rows(1..3, ~U[2026-11-25 08:00:00Z]) ++
                  grouped_rows(4..6, ~U[2026-11-20 08:00:00Z]),
                %{"Yesterday 08:00" => 1, "2026-11-20 08:00" => 1}}
    end

    test "the answers last one page read: the next search reads Yesterday against its own clock" do
      indexer = grouped!(%{})
      grouped_page([{"Yesterday 08:00", 1, 2}])

      assert traced_search(indexer) ==
               {grouped_rows(1..2, ~U[2026-11-25 08:00:00Z]), %{"Yesterday 08:00" => 1}}

      ConfigCase.put_env(Native, clock: fn -> ~U[2026-11-28 12:00:00Z] end)

      assert traced_search(indexer) ==
               {grouped_rows(1..2, ~U[2026-11-27 08:00:00Z]), %{"Yesterday 08:00" => 1}}
    end

    defp header_page(header, dates) do
      rows =
        for {date, i} <- Enum.with_index(dates, 1) do
          ~s(<tr class="default"><td><a href="/?c=1_2">c</a></td>) <>
            ~s(<td><a href="/view/#{i}">[Group] Frieren - 0#{i} [1080p]</a></td>) <>
            ~s(<td><a href="magnet:?xt=urn:btih:#{String.duplicate("#{i}", 40)}">m</a></td>) <>
            ~s(<td>1.0 GiB</td><td>#{date}</td></tr>)
        end

      page = """
      <!doctype html><html><body><table class="torrent-list"><tbody>
      <tr class="h"><td colspan="6"><b>#{header}</b></td></tr>
      #{Enum.join(rows, "\n")}
      </tbody></table></body></html>
      """

      route(%{"nyaa.test" => fn _conn, _query -> page end})
    end

    defp header!(filters \\ []),
      do:
        nyaa!(
          &put_in(&1, ["search", "rows", "dateheaders"], %{
            "selector" => "td[colspan] > b",
            "filters" => filters
          })
        )

    test "a date header that 5 undated rows share is read once, and so is the text their empty date cells give" do
      indexer = header!()
      header_page("Yesterday 08:00", List.duplicate("", 5))

      assert traced_search(indexer) ==
               {for(i <- 1..5, do: {"[Group] Frieren - 0#{i} [1080p]", ~U[2026-11-25 08:00:00Z]}),
                %{"Yesterday 08:00" => 1, " -00:00" => 1}}
    end

    test "a fuzzytime filter on a date header that 5 undated rows share reads each of its two texts once" do
      indexer = header!([%{"name" => "fuzzytime"}])
      header_page("Yesterday 08:00", List.duplicate("", 5))

      assert traced_search(indexer) ==
               {for(i <- 1..5, do: {"[Group] Frieren - 0#{i} [1080p]", ~U[2026-11-25 08:00:00Z]}),
                %{"Yesterday 08:00" => 1, "2026-11-25T08:00:00Z" => 1, " -00:00" => 1}}
    end

    test "a date header that does not read is read once, and drops each undated row under it" do
      indexer = header!()
      header_page("not a date", ["", "", "2026-11-20 08:00", ""])

      assert traced_search(indexer) ==
               {[{"[Group] Frieren - 03 [1080p]", ~U[2026-11-20 08:00:00Z]}],
                %{"not a date" => 1, " -00:00" => 1, "2026-11-20T08:00:00Z" => 1}}
    end

    test "a fuzzytime field before a .Result selector is read once across the page's worker rounds" do
      fields = [
        {"date", %{"selector" => "td:nth-child(5)", "filters" => [%{"name" => "fuzzytime"}]}},
        {"size_again",
         %{
           "selector" => "{{ if .Result.date }}td:nth-child(4){{ else }}td:nth-child(6){{ end }}",
           "optional" => true
         }}
      ]

      indexer = nyaa!(with_fields(fields))

      route(%{
        "nyaa.test" => fn _conn, _query ->
          nyaa_page(frieren(List.duplicate("Yesterday 08:00", 3)))
        end
      })

      assert traced_search(indexer) ==
               {for(i <- 1..3, do: {"[Group] Frieren - 0#{i} [1080p]", ~U[2026-11-25 08:00:00Z]}),
                %{"Yesterday 08:00" => 1, "2026-11-25T08:00:00Z" => 1}}
    end
  end
end
