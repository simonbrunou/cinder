defmodule Cinder.Acquisition.Indexer.CardigannResultValuesTest do
  # #1838: the `.Result` value of the six fields Prowlarr's `ParseFields` interprets and
  # definitions read (`Cinder.Acquisition.Indexer.Cardigann.ResultValue`), through the real
  # `Cinder.Acquisition.IndexerSource.Native` on the API- and Nyaa-shaped test definitions
  # (`Cinder.CardigannFixtures`), behind the `Cinder.CardigannStub` plug.
  #
  # Not async: Native's clock is Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.ConfigCase

  @now ~U[2026-11-26 12:00:00Z]
  @key "k3y-0f-the-t3st"
  @name "Dune.2021.1080p.BluRay.x264-GRP"
  @frieren "[Group] Frieren - 01 [1080p]"

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp api!(edit) do
    setup!([{"api.yml", api_like(edit)}], [{"api.yml", api_base(), %{"apikey" => @key}}])
  end

  # `name` first, the definition's other fields less those `pairs` names, then `pairs` in their
  # order, and `title` last, written from `template`.
  defp with_fields(definition, pairs, template) do
    update_in(definition, ["search", "fields"], fn %{values: values} ->
      replaced = MapSet.new(["title" | Enum.map(pairs, &elem(&1, 0))])
      kept = Enum.reject(values, fn {name, _field} -> name in replaced end)

      obj(
        [{"name", %{"selector" => "name"}} | kept] ++
          pairs ++ [{"title", %{"text" => template}}]
      )
    end)
  end

  defp texts(pairs), do: Enum.map(pairs, fn {name, text} -> {name, %{"text" => text}} end)

  defp dune_page(rows \\ [%{id: 1, name: @name, size: 8_589_934_592, category: 1}]),
    do: {200, "application/json", api_page(rows)}

  defp search!(page) do
    route(%{"api.test" => fn _conn, _query -> page end})
    assert {:ok, rows, _report} = Native.search_movie_query("dune", [])
    rows
  end

  describe "a field the census found read by a later field" do
    test "reads the value ParseFields gives it, and the row's link stays the page's" do
      fields =
        texts([
          {"files", "1 file"},
          {"year", "(2021)"},
          {"genre", "Sci_Fi Action,Action"},
          {"details", "/torrents/1"},
          {"download", "/torrent/download/1.abc"},
          {"imdbid", "tt0123456"}
        ])

      template =
        "{{ .Result.name }} files={{ .Result.files }}" <>
          ~S(|single={{ if eq .Result.files "1" }}yes{{ else }}no{{ end }}) <>
          "|year={{ .Result.year }}|genre={{ .Result.genre }}|details={{ .Result.details }}" <>
          "|download={{ .Result.download }}|imdbid={{ .Result.imdbid }}"

      api!(&with_fields(&1, fields, template))

      assert [row] = search!(dune_page())

      assert row.title ==
               "#{@name} files=1|single=yes|year=2021|genre=Sci Fi, Action" <>
                 "|details=https://api.test/torrents/1" <>
                 "|download=https://api.test/torrent/download/1.abc|imdbid=123456"

      assert row.download_url == "https://api.test/torrent/download/1.abc"
    end

    test "a relative details link resolves against the page's URL, not the site link" do
      api!(&with_fields(&1, texts([{"details", "torrents/1"}]), "{{ .Result.details }}"))

      assert [row] = search!(dune_page())
      assert row.title == "https://api.test/api/torrents/torrents/1"
    end

    test "a value with no digit, a decimal and a magnet read as #1838 sets" do
      fields =
        texts([
          {"year", "n/a"},
          {"files", "1.5"},
          {"imdbid", "none"},
          {"download", "magnet:?xt=urn:btih:abc"}
        ])

      template =
        "year={{ .Result.year }}|files={{ .Result.files }}" <>
          "|if={{ if .Result.files }}y{{ else }}n{{ end }}|imdbid={{ .Result.imdbid }}" <>
          "|download={{ .Result.download }}"

      api!(&with_fields(&1, fields, template))

      assert [row] = search!(dune_page())
      assert row.title == "year=0|files=|if=n|imdbid=0|download=magnet:?xt=urn:btih:abc"
      assert row.download_url == "magnet:?xt=urn:btih:abc"
    end

    test "an optional field whose selector matches nothing stays nil, not interpreted" do
      fields = [
        {"files", %{"selector" => "no_such_key", "optional" => "true"}},
        {"details", %{"selector" => "no_such_key", "optional" => "true"}}
      ]

      template =
        "{{ if .Result.files }}y{{ else }}n{{ end }}|{{ .Result.files }}|{{ .Result.details }}"

      api!(&with_fields(&1, fields, template))

      assert [row] = search!(dune_page())
      assert row.title == "n||"
    end

    test "a name outside the six keeps its text, ParseFields' other names included" do
      # `imdb` shares `imdbid`'s case in ParseFields, and `size`, `seeders`, `date` and
      # `category` are names it rewrites; #1838's first decision leaves them as text.
      fields =
        texts([
          {"files_raw", "1 file"},
          {"imdb", "tt0123456"},
          {"tmdbid", "tmdb 77"},
          {"size", "1.4 GiB"},
          {"seeders", "5 seeds"},
          {"date", "2026-11-25 10:30"},
          {"category", " 1 "}
        ])

      template =
        "{{ .Result.files_raw }}|{{ .Result.imdb }}|{{ .Result.tmdbid }}|{{ .Result.size }}" <>
          "|{{ .Result.seeders }}|{{ .Result.date }}|{{ .Result.category }}"

      api!(&with_fields(&1, fields, template))

      assert [row] = search!(dune_page())
      assert row.title == "1 file|tt0123456|tmdb 77|1.4 GiB|5 seeds|2026-11-25 10:30| 1"
    end

    test "a selector that reads an interpreted field gets its value in the .Result round" do
      # `files` reads `2 files` from the sixth cell, which interprets as `2`: the selector then
      # picks the title's link. The text `2 files` would pick `td.none`, which matches nothing.
      files = {"files", %{"selector" => "td:nth-child(6)"}}
      assert [found] = probe_search!(&with_probe(&1, files, ~S|eq .Result.files "2"|), %{})
      assert found.title == @frieren
    end
  end

  # The Nyaa definition with `field` and a `probe` field before its title, whose selector picks
  # the title's link when `condition` holds and `td.none`, which matches nothing, when it does
  # not; the title reads the probe, so a row stays only when `condition` held.
  defp with_probe(definition, {name, _field} = field, condition) do
    update_in(definition, ["search", "fields"], fn %{values: values} ->
      values = List.keydelete(values, name, 0)
      {before, [{"title", _title} | rest]} = Enum.split_while(values, &(elem(&1, 0) != "title"))

      selector =
        "{{ if #{condition} }}td:nth-child(2) a:last-of-type{{ else }}td.none{{ end }}"

      fields = [
        field,
        {"probe", %{"selector" => selector}},
        {"title", %{"text" => "{{ .Result.probe }}"}}
      ]

      obj(before ++ fields ++ rest)
    end)
  end

  defp probe_search!(edit, secrets) do
    [indexer] = setup!([{"nyaa.yml", nyaa_like(edit)}], [{"nyaa.yml", nyaa_base(), secrets}])

    row = %{
      id: 1,
      title: @frieren,
      magnet: "magnet:?xt=urn:btih:#{String.duplicate("1", 40)}",
      size: "1.4 GiB",
      date: "2026-11-25 10:30",
      cat: "1_2",
      seeders: "2 files"
    }

    route(%{"nyaa.test" => fn _conn, _query -> nyaa_page([row]) end})

    assert {:ok, rows, report} = Native.search_tv_query("frieren", categories: [5070])
    assert %{outcome: :asked} = report.indexers[{"native", indexer.id}]
    rows
  end

  # The Nyaa definition with a `passkey` setting, sent in the search's query when `sent?`.
  defp with_passkey(definition, sent?) do
    setting = %{"name" => "passkey", "type" => "password", "label" => "Passkey"}
    definition = Map.update!(definition, "settings", &(&1 ++ [setting]))

    if sent? do
      update_in(definition, ["search", "inputs"], fn %{values: values} ->
        obj(values ++ [{"k", "{{ .Config.passkey }}"}])
      end)
    else
      definition
    end
  end

  describe "a link that would take a secret from the page's URL" do
    # The API definition's page URL is `https://api.test/api/torrents/filter?api_token=<key>&…`.
    # An empty or fragment-only reference keeps that query when it resolves.
    @read "d={{ .Result.details }}|l={{ .Result.download }}"

    test "reads nil, and the row's link stays as the download text gives it" do
      api!(&with_fields(&1, texts([{"details", "#top"}, {"download", "#top"}]), @read))

      assert [row] = search!(dune_page())
      assert row.title == "d=|l="
      refute row.title =~ @key

      assert row.download_url ==
               "https://api.test/api/torrents/filter?api_token=#{@key}&name=dune#top"
    end

    test "control: the same reference on a page whose URL holds no secret resolves" do
      edit = fn definition ->
        definition
        |> with_fields(texts([{"details", "#top"}, {"download", "#top"}]), @read)
        |> put_in(["search", "inputs"], obj([{"name", "{{ .Keywords }}"}]))
      end

      api!(edit)

      assert [row] = search!(dune_page())
      link = "https://api.test/api/torrents/filter?name=dune#top"
      assert row.title == "d=#{link}|l=#{link}"
    end

    # On the Nyaa definition, a `details` text of `#top` keeps the page's query, which holds the
    # passkey when the search sends it. The probe selector of the `.Result` round reads it.
    @details {"details", %{"text" => "#top"}}

    test "reads nil in the .Result round of an HTML page" do
      edit = &(&1 |> with_passkey(true) |> with_probe(@details, ".Result.details"))
      assert probe_search!(edit, %{"passkey" => @key}) == []
    end

    test "control: the .Result round reads the link on a page whose URL holds no secret" do
      edit = &(&1 |> with_passkey(false) |> with_probe(@details, ".Result.details"))
      assert [found] = probe_search!(edit, %{"passkey" => @key})
      assert found.title == @frieren
    end
  end

  describe "the row's download_url, as it was before #1838" do
    # `{download link the page writes, download_url}`; nil drops the row.
    @links [
      {"/torrent/download/1.abc", "https://api.test/torrent/download/1.abc"},
      {"torrent/download/2.abc", "https://api.test/api/torrents/torrent/download/2.abc"},
      {"https://other.test/x?y=1", "https://other.test/x?y=1"},
      {"?page=2", "https://api.test/api/torrents/filter?page=2"},
      {"#top", "https://api.test/api/torrents/filter?api_token=#{@key}&name=dune#top"},
      {"//cdn.test/p", "https://cdn.test/p"},
      {"/a/../b", "https://api.test/b"},
      {"magnet:?xt=urn:btih:abc", "magnet:?xt=urn:btih:abc"},
      {"ftp://x/y", nil},
      {"http:foo", nil},
      {"a b", nil},
      {"", nil}
    ]

    defp link_page do
      data =
        @links
        |> Enum.with_index(1)
        |> Enum.map(fn {{link, _url}, i} ->
          attributes =
            obj([
              {"name", "Row.#{i}"},
              {"size", 1_000},
              {"category_id", 1},
              {"download_link", link},
              {"created_at", "2026-11-25T10:30:00.000000Z"}
            ])

          obj([{"type", "torrent"}, {"id", i}, {"attributes", attributes}])
        end)

      body = Jason.encode!(obj([{"data", data}, {"meta", obj([{"total", length(data)}])}]))
      {200, "application/json", body}
    end

    defp expected do
      for {{_link, url}, i} <- Enum.with_index(@links, 1), url, do: {"Row.#{i}", url}
    end

    defp links(rows), do: rows |> Enum.map(&{&1.title, &1.download_url}) |> Enum.sort()

    test "a download link read by a selector" do
      api!(& &1)
      assert links(search!(link_page())) == Enum.sort(expected())
    end

    test "a download text with blank space around the link" do
      fields = [
        {"link", %{"selector" => "download_link"}},
        {"download", %{"text" => "  {{ .Result.link }}  "}}
      ]

      api!(&with_fields(&1, fields, "{{ .Result.name }}"))
      assert links(search!(link_page())) == Enum.sort(expected())
    end
  end
end
