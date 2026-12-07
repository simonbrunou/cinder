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
  alias Cinder.ConfigCase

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
    test "a filter whose output passes the chain's cap fails the indexer with its tag and starts no backoff" do
      grow = [%{"name" => "re_replace", "args" => ["(.)", "$1$1$1$1$1$1$1$1$1$1"]}]
      indexer = nyaa!(&preprocessing(&1, grow))
      page = nyaa_page(frieren(20))
      # The page fits the cap, so only the filter's output passes it.
      assert byte_size(page) <= Template.output_cap()
      assert byte_size(page) * 10 > Template.output_cap()
      route(%{"nyaa.test" => fn _conn, _query -> page end})

      assert {[], outcomes} = search_answer(search())
      assert outcomes == %{indexer.id => {:failed, :filter_output_cap}}

      # Recorded as a partial page, as a field's limit is, not as a failure.
      status = IndexerStatus.read([indexer])[indexer.id]
      assert status.backoff == :none
      assert {status.last_partial, status.last_partial_at} == {:filter_output_cap, @now}
      assert status.last_failure == nil
    end

    # A regex filter's time grows with the square of the text's size, so a long page gets none.
    test "a page past the chain's cap is not filtered and reads as a partial page" do
      # The filter would strip the padding back under the cap, so only a page that never reaches
      # the filter reads as a partial page.
      strip = [%{"name" => "re_replace", "args" => ["~+", ""]}]
      indexer = nyaa!(&preprocessing(&1, strip))
      small = nyaa_page(frieren(2))
      refute small =~ "~"
      padded = small <> "<!-- " <> String.duplicate("~", Template.output_cap()) <> " -->"

      # The control: the page under the cap reads its rows through the same filter.
      route(%{"nyaa.test" => fn _conn, _query -> small end})
      assert {:ok, [_, _], _report} = search()

      Repo.delete_all(IndexerStatus)
      route(%{"nyaa.test" => fn _conn, _query -> padded end})
      assert {[], outcomes} = search_answer(search())
      assert outcomes == %{indexer.id => {:failed, :filter_output_cap}}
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
