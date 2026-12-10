defmodule Cinder.Acquisition.Indexer.CardigannJsonXmlTest do
  # #1678: the Cardigann adapter on definitions that answer JSON or XML, in a non-UTF-8 encoding,
  # through the real `Cinder.Acquisition.IndexerSource.Native`, on definitions and answers
  # written for Cinder (`Cinder.CardigannFixtures`), behind the `Cinder.CardigannStub` plug.
  #
  # Not async: Native's clock is Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures

  alias Cinder.Acquisition.Indexer.Cardigann
  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.ConfigCase

  @now ~U[2026-11-26 12:00:00Z]
  # A filter that hits `BoundedRegex`'s match limit on `@backtracks`, and on no other title.
  @limit_filter %{"name" => "re_replace", "args" => ["^(a+)+$", "x"]}
  @backtracks String.duplicate("a", 30) <> "!"
  @key "k3y-0f-the-t3st"

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp outcomes(%Report{indexers: indexers}),
    do: Map.new(indexers, fn {{"native", id}, %{outcome: outcome}} -> {id, outcome} end)

  defp search_answer({:ok, rows, report}), do: {rows, outcomes(report)}
  defp search_answer({:error, {:no_indexer_answered, report}}), do: {[], outcomes(report)}

  defp api!(edit \\ & &1) do
    [indexer] =
      setup!([{"api.yml", api_like(edit)}], [{"api.yml", api_base(), %{"apikey" => @key}}])

    indexer
  end

  defp rss!(edit \\ & &1) do
    [indexer] = setup!([{"rss.yml", rss_like(edit)}], [{"rss.yml", rss_base(), %{}}])
    indexer
  end

  defp json(body), do: {200, "application/json", body}
  defp xml(body), do: {200, "application/rss+xml", body}

  defp dune(n \\ 1) do
    for i <- 1..n//1 do
      %{id: i, name: "Dune.2021.1080p.BluRay.x264-GRP#{i}", size: 8_589_934_592, category: 1}
    end
  end

  # The fields with `name` read first and a `title` built last from `template`, so a test can
  # read the other fields' values in the row's title.
  defp titled(definition, template, selector \\ "name") do
    update_in(definition, ["search", "fields"], fn %{values: values} ->
      kept = List.keydelete(values, "title", 0)
      obj([{"name", %{"selector" => selector}} | kept] ++ [{"title", %{"text" => template}}])
    end)
  end

  defp put_field(definition, name, field) do
    update_in(definition, ["search", "fields"], fn %{values: values} ->
      obj(List.keystore(values, name, 0, {name, field}))
    end)
  end

  defp put_response(definition, response) do
    update_in(definition, ["search", "paths"], fn [path] ->
      [Map.put(path, "response", response)]
    end)
  end

  defp put_rows(definition, key, value), do: put_in(definition, ["search", "rows", key], value)

  defp titles(rows), do: Enum.map(rows, & &1.title)

  describe "a JSON API definition" do
    test "the rows selector is a template, rendered with the search's variables" do
      # No noResultsMessage: the answer below holds an empty `data` list.
      indexer =
        api!(fn definition ->
          definition
          |> put_response(%{"type" => "json"})
          |> put_rows("selector", "{{ if .Keywords }}data{{ else }}latest{{ end }}")
        end)

      latest = Jason.decode!(api_page(dune()), objects: :ordered_objects)["data"]
      page = Jason.encode!(obj([{"data", []}, {"latest", latest}]))
      route(%{"api.test" => fn _conn, _query -> json(page) end})

      # A search has keywords, so it reads `data`; the keywordless Test reads `latest`.
      assert {:ok, [], _report} = Native.search_movie_query("dune", [])
      assert {:ok, %{outcome: :success}} = Native.test_indexer(indexer.id)
    end

    test "a case reads * for a JSON null, and a missing or refused value skips the case" do
      star = %{
        "selector" => "promo",
        "optional" => "true",
        "case" => obj([{"x", "1"}, {"*", "star"}])
      }

      api!(fn definition ->
        definition
        |> put_field("promo", star)
        |> titled("{{ .Result.name }} p{{ .Result.promo }}")
      end)

      page =
        Jason.encode!(
          obj([
            {"data",
             for {promo, i} <- Enum.with_index([nil, :missing, obj([{"k", 1}]), "x", "y"], 1) do
               attributes =
                 [{"name", "Dune.2021.1080p-P#{i}"}, {"download_link", "https://api.test/d/#{i}"}] ++
                   if(promo == :missing, do: [], else: [{"promo", promo}])

               obj([{"id", i}, {"attributes", obj(attributes)}])
             end}
          ])
        )

      route(%{"api.test" => fn _conn, _query -> json(page) end})

      assert {:ok, rows, _report} = Native.search_movie_query("dune", [])

      assert titles(rows) == [
               "Dune.2021.1080p-P1 pstar",
               "Dune.2021.1080p-P2 p",
               "Dune.2021.1080p-P3 p",
               "Dune.2021.1080p-P4 p1",
               "Dune.2021.1080p-P5 pstar"
             ]
    end

    test "rows.multiple makes a row of each object of the attribute's array" do
      api!(fn definition ->
        definition
        |> put_rows("selector", "groups")
        |> put_rows("attribute", "torrents")
        |> put_rows("multiple", true)
        |> put_in(
          ["search", "rows"],
          definition["search"]["rows"]
          |> Map.delete("count")
          |> Map.merge(%{"selector" => "groups", "attribute" => "torrents", "multiple" => true})
        )
      end)

      torrent = fn i ->
        obj([{"name", "Dune.2021.1080p-M#{i}"}, {"download_link", "https://api.test/d/#{i}"}])
      end

      page =
        Jason.encode!(
          obj([
            {"groups",
             [
               obj([{"torrents", [torrent.(1), 5, torrent.(2)]}]),
               # No `torrents`: the group's own name and link must not make a row.
               obj([{"name", "Dune.2021.1080p-GROUP"}, {"download_link", "https://api.test/g"}]),
               obj([{"torrents", [torrent.(3)]}])
             ]}
          ])
        )

      route(%{"api.test" => fn _conn, _query -> json(page) end})
      assert {:ok, rows, _report} = Native.search_movie_query("dune", [])
      assert titles(rows) == ["Dune.2021.1080p-M1", "Dune.2021.1080p-M2", "Dune.2021.1080p-M3"]
    end

    test "noResultsMessage gives no rows when the body holds it, and a blank one on a blank body" do
      indexer = api!()
      route(%{"api.test" => fn _conn, _query -> json(~S({"data":[], "meta": {"total": 0}})) end})
      assert {:ok, [], report} = Native.search_movie_query("dune", [])
      assert outcomes(report) == %{indexer.id => :asked}

      # The message is a plain substring: a body that holds it gives no rows, though it has one.
      page = api_page(dune()) <> ~S( "data":[])
      route(%{"api.test" => fn _conn, _query -> json(page) end})
      assert {:ok, [], _report} = Native.search_movie_query("dune", [])

      Repo.delete_all(IndexerStatus)
      blank = api!(&put_response(&1, %{"type" => "json", "noResultsMessage" => ""}))
      route(%{"api.test" => fn _conn, _query -> json(" ") end})
      assert {[], outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert outcomes[blank.id] == :asked

      # A blank message matches only a blank body: a body with a row reads that row.
      route(%{"api.test" => fn _conn, _query -> json(api_page(dune())) end})
      assert {:ok, rows, _report} = Native.search_movie_query("dune", [])
      assert [_row] = Enum.filter(rows, &(&1.indexer_id == blank.id))
    end

    test "a rows.count below 1 gives no rows, and one that does not read as a number changes nothing" do
      api!()
      route(%{"api.test" => fn _conn, _query -> json(api_page(dune(2), total: 0)) end})
      assert {:ok, [], _report} = Native.search_movie_query("dune", [])

      route(%{"api.test" => fn _conn, _query -> json(api_page(dune(2), total: "many")) end})
      assert {:ok, [_, _], _report} = Native.search_movie_query("dune", [])

      route(%{
        "api.test" => fn _conn, _query -> json(api_page(dune(2), total: 3_000_000_000)) end
      })

      assert {:ok, [_, _], _report} = Native.search_movie_query("dune", [])
    end

    test "a body that is not JSON, or with no rows list, fails the indexer" do
      indexer = api!()

      for {body, failure} <- [
            {"<html>maintenance</html>", :invalid_json},
            {~S({"data": [1,]}), :invalid_json},
            {~S({"error": "token expired"}), :no_results_list},
            {~S({"data": {"id": 1}}), :no_results_list}
          ] do
        Repo.delete_all(IndexerStatus)
        route(%{"api.test" => fn _conn, _query -> json(body) end})
        assert {[], outcomes} = search_answer(Native.search_movie_query("dune", []))
        assert {body, outcomes[indexer.id]} == {body, {:failed, failure}}
      end
    end

    test "a limit or a transport failure never carries the API key the stub saw" do
      indexer = api!()

      for {answer, outcome} <- [
            {{429, "application/json", ~s({"message": "slow down, #{@key}"})},
             &match?({:failed, {:limit, %DateTime{}}}, &1)},
            {{:transport, :econnrefused}, &(&1 == {:failed, :connection_refused})}
          ] do
        Repo.delete_all(IndexerStatus)
        route(%{"api.test" => fn _conn, _query -> answer end})

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            send(self(), {:answer, Native.search_movie_query("dune", [])})
          end)

        assert_received {:answer, answer}
        assert {[], outcomes} = search_answer(answer)
        assert outcome.(outcomes[indexer.id])
        assert [{"api.test", _path, %{"api_token" => @key}}] = requests()
        refute inspect(answer) =~ "k3y-0f"
        refute log =~ "k3y-0f"
      end
    end

    test "one page reads 1,000 rows: a 1,001st row whose title would hit the regex limit is never read" do
      indexer =
        api!(&put_field(&1, "title", %{"selector" => "name", "filters" => [@limit_filter]}))

      last = %{id: 1_001, name: @backtracks, size: 1, category: 1}
      route(%{"api.test" => fn _conn, _query -> json(api_page(dune(1_000) ++ [last])) end})

      assert {kept, outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert length(kept) == 1_000
      assert List.last(kept).download_url == "https://api.test/torrent/download/1000.abc"
      assert outcomes == %{indexer.id => :asked}

      # The positive control: the same row within the first 1,000 hits the limit.
      route(%{"api.test" => fn _conn, _query -> json(api_page([last | dune(999)])) end})
      assert {_kept, outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert outcomes == %{indexer.id => {:failed, :regex_limit}}
    end
  end

  defp items(n),
    do:
      for(i <- 1..n//1, do: %{title: "Dune.2021.2160p-X#{i}", id: i, size: 4_000, category: 2000})

  describe "an XML feed definition" do
    test "an attribute the element lacks reads nothing: no download link, no size" do
      rss!()
      [kept, unlinked, unsized] = items(3)
      unsized = %{unsized | size: 4_001}

      page =
        [kept, unlinked, unsized]
        |> rss_page()
        |> String.replace(~s(url="#{rss_base()}download/#{unlinked.id}.torrent" ), "")
        |> String.replace(~s(length="#{unsized.size}" ), "")

      route(%{"rss.test" => fn _conn, _query -> xml(page) end})
      assert {:ok, rows, _report} = Native.search_movie_query("dune", [])

      # The item with no enclosure url has no download link, so the row drops.
      assert titles(rows) == [kept.title, unsized.title]
      assert Enum.map(rows, & &1.size) == [kept.size, nil]
    end

    test "a page with a DTD or an entity declaration fails, its entities never expanded" do
      indexer = rss!()

      for extra <- [
            ~s(<!DOCTYPE rss [<!ENTITY big "#{String.duplicate("x", 50)}">]>\n),
            ~s(<!DOCTYPE rss SYSTEM "https://rss.test/rss.dtd">\n),
            ~s(<!ENTITY big "x">\n)
          ] do
        Repo.delete_all(IndexerStatus)
        route(%{"rss.test" => fn _conn, _query -> xml(rss_page(items(1), extra: extra)) end})
        assert {[], outcomes} = search_answer(Native.search_movie_query("dune", []))
        assert outcomes[indexer.id] == {:failed, :xml_dtd}
      end
    end

    test "a page that is not XML fails the indexer" do
      indexer = rss!()

      for body <- ["<rss><channel><item></channel></rss>", "not xml at all", ""] do
        Repo.delete_all(IndexerStatus)
        route(%{"rss.test" => fn _conn, _query -> xml(body) end})
        assert {[], outcomes} = search_answer(Native.search_movie_query("dune", []))
        assert {body, outcomes[indexer.id]} == {body, {:failed, :invalid_xml}}
      end
    end

    test "one page reads 1,000 items and an XML body of one byte over the cap fails" do
      indexer =
        rss!(&put_field(&1, "title", %{"selector" => "title", "filters" => [@limit_filter]}))

      last = %{hd(items(1)) | title: @backtracks, id: 1_001}
      route(%{"rss.test" => fn _conn, _query -> xml(rss_page(items(1_000) ++ [last])) end})
      # A 1,001st item whose title would hit the regex limit is never read.
      assert {kept, outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert length(kept) == 1_000
      assert outcomes == %{indexer.id => :asked}

      # The positive control: the same item within the first 1,000 hits the limit.
      Repo.delete_all(IndexerStatus)
      route(%{"rss.test" => fn _conn, _query -> xml(rss_page([last | items(999)])) end})
      assert {_kept, outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert outcomes == %{indexer.id => {:failed, :regex_limit}}

      page = rss_page(items(1))
      over = page <> "<!--" <> String.duplicate("x", 2_097_153 - byte_size(page) - 7) <> "-->"
      Repo.delete_all(IndexerStatus)
      route(%{"rss.test" => fn _conn, _query -> xml(over) end})
      assert {[], outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert outcomes == %{indexer.id => {:failed, :too_large}}
    end
  end

  describe "a definition with pinned certificates" do
    # The TLS rule itself runs on a real HTTPS server in `Cinder.HTTPPolicy.PinnedAdapterTest`;
    # the search and the grab both build their requests through `Cardigann.copy/1`.
    test "a copy's request holds the pins for its stored base URL's host" do
      hex = "0123456789ABCDEF0123456789abcdef01234567"

      definition =
        nyaa_like(fn definition ->
          definition
          |> Map.put("links", [nyaa_base(), "https://Mirror.test/"])
          |> Map.put("certificates", [hex])
        end)

      [indexer] =
        setup!([{"nyaa.yml", definition}], [{"nyaa.yml", "https://Mirror.test/", %{}}])

      assert {:ok, copy} = Cardigann.copy(indexer)
      request = copy.request.(%{deadline_at: 0}, @now)
      assert request.certificate_pins == {"Mirror.test", [Base.decode16!(hex, case: :mixed)]}
    end
  end

  describe "a definition in windows-1251" do
    # Req.Test's plug step refuses a query string that is not UTF-8 before the stub runs, so this
    # test does not read the keywords' bytes.
    test "its page reads in windows-1251 over a Content-Type that names UTF-8" do
      definition =
        nyaa_like(fn definition ->
          definition
          |> Map.put("encoding", "windows-1251")
          |> update_in(["search", "fields", "title"], fn title ->
            Map.update(
              title,
              "filters",
              [%{"name" => "urldecode"}],
              &(&1 ++ [%{"name" => "urldecode"}])
            )
          end)
        end)

      [_indexer] = setup!([{"nyaa.yml", definition}], [{"nyaa.yml", nyaa_base(), %{}}])

      page =
        nyaa_page([
          %{
            # urldecode reads "%C4%FE%ED%E0" in windows-1251.
            title: "[Group] WORD - 01 [1080p] %C4%FE%ED%E0",
            magnet: "magnet:?xt=urn:btih:" <> String.duplicate("1", 40),
            size: "1.4 GiB",
            date: "2026-11-25 10:30",
            cat: "1_2"
          }
        ])

      # "Фрирен" written in windows-1251 by hand.
      bytes = String.replace(page, "WORD", <<0xD4, 0xF0, 0xE8, 0xF0, 0xE5, 0xED>>)
      route(%{"nyaa.test" => fn _conn, _query -> {200, "text/html; charset=utf-8", bytes} end})

      assert {:ok, [row], _report} = Native.search_tv_query("frieren", categories: [5070])
      assert row.title == "[Group] Фрирен - 01 [1080p] Дюна"
    end

    # `é` is outside windows-1251: it goes out as .NET's best fit `e` (#1803).
    @passkey "Пароль-ключ-é"

    # No template reads the passkey: the keywords carry it into the query, so only the value
    # check sees it. A host the keywords fill is no credential host, since the definition cannot
    # name it; here their ASCII letters alone.
    defp secret_search!(host, keywords) do
      unread = fn definition ->
        definition
        |> Map.put("encoding", "windows-1251")
        |> Map.update!(
          "settings",
          &(&1 ++ [%{"name" => "passkey", "type" => "password", "label" => "Passkey"}])
        )
        |> put_in(["search", "paths"], [
          %{"path" => host, "inputs" => obj([{"q", "{{ .Keywords }}"}])}
        ])
      end

      [indexer] =
        setup!([{"nyaa.yml", nyaa_like(unread)}], [
          {"nyaa.yml", nyaa_base(), %{"passkey" => @passkey}}
        ])

      route(%{
        "frieren.mirror.test" => fn _conn, _query -> nyaa_page([]) end,
        "nyaa.test" => fn _conn, _query -> nyaa_page([]) end
      })

      {_rows, outcomes} = search_answer(Native.search_tv_query(keywords, categories: [5070]))
      {Map.fetch!(outcomes, indexer.id), requests()}
    end

    @mirror ~S(https://{{ re_replace .Keywords "[^a-z]" "" }}.mirror.test/)

    test "a query holding a secret's windows-1251 bytes is not sent off the credential hosts" do
      assert {{:failed, :secret_host}, []} = secret_search!(@mirror, "frieren " <> @passkey)
    end

    test "the same query without the secret is sent to the keywords' host" do
      assert {outcome, [{"frieren.mirror.test", "/", %{"q" => "frieren"}}]} =
               secret_search!(@mirror, "frieren")

      refute match?({:failed, _}, outcome)
    end

    test "the secret's windows-1251 bytes pass the check on a credential host" do
      # Req.Test refuses a query that is not UTF-8 before its stub runs, so the request that
      # passed the check ends as a transport failure, not as :secret_host.
      assert {outcome, []} =
               secret_search!("https://nyaa.test/", "frieren " <> @passkey)

      assert outcome == {:failed, :connection_failed}
    end

    test "the same credential host answers a query of ASCII keywords" do
      assert {:asked, [{"nyaa.test", "/", %{"q" => "frieren"}}]} =
               secret_search!("https://nyaa.test/", "frieren")
    end
  end
end
