defmodule Cinder.Acquisition.Indexer.CardigannSearchTest do
  # The Cardigann adapter (#1671) through the real `Cinder.Acquisition.IndexerSource.Native`, on
  # definitions and pages written for Cinder (`Cinder.CardigannFixtures`), behind the
  # `Cinder.CardigannStub` plug. Every page runs through a real parser worker, but in the worker
  # crash and deadline tests, which start a stub `erl` in its place.
  #
  # Not async: Native's clock is Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures
  import Ecto.Query

  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.ConfigCase
  alias Cinder.Indexers
  alias Cinder.Indexers.Definitions
  alias Cinder.Indexers.Definitions.{Loader, LoadResult}
  alias Cinder.Test.OsProcess

  @now ~U[2026-11-26 12:00:00Z]

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp outcomes(%Report{indexers: indexers}),
    do: Map.new(indexers, fn {{"native", id}, %{outcome: outcome}} -> {id, outcome} end)

  defp frieren(n \\ 1) do
    for i <- 1..n//1 do
      %{
        id: i,
        title: "[Group] Frieren - #{String.pad_leading(Integer.to_string(i), 2, "0")} [1080p]",
        magnet: "magnet:?xt=urn:btih:#{String.duplicate(Integer.to_string(rem(i, 10)), 40)}",
        size: "1.4 GiB",
        date: "2026-11-25 10:30",
        cat: "1_2"
      }
    end
  end

  # A second Nyaa-shaped definition on its own site, to answer beside the one under test.
  defp other_nyaa,
    do: nyaa_like(&%{&1 | "id" => "cindertestother", "links" => ["https://other.test/"]})

  defp nyaa!(edit \\ & &1) do
    [indexer] = setup!([{"nyaa.yml", nyaa_like(edit)}], [{"nyaa.yml", nyaa_base(), %{}}])
    indexer
  end

  defp t9!(edit \\ & &1, base \\ torrent9_base()) do
    definition = torrent9_like(&(&1 |> without_download() |> edit.()))
    [indexer] = setup!([{"t9.yml", definition}], [{"t9.yml", base, %{}}])
    indexer
  end

  defp t9_rows(titles),
    do:
      for(
        {title, i} <- Enum.with_index(titles, 1),
        do: %{
          title: title,
          href: "/details/#{i}",
          size: "1,4 Go",
          icon: "film",
          date: "25/11/2026"
        }
      )

  # A 200 HTML answer whose body comes with `content-encoding: encoding`.
  defp encoded(conn, encoding, body) do
    conn
    |> Plug.Conn.put_resp_content_type("text/html")
    |> Plug.Conn.put_resp_header("content-encoding", encoding)
    |> Plug.Conn.send_resp(200, body)
  end

  # The answer Native gives a lone indexer: rows when it was asked, else its report.
  defp search_answer({:ok, rows, report}), do: {rows, outcomes(report)}
  defp search_answer({:error, {:no_indexer_answered, report}}), do: {[], outcomes(report)}

  describe "a Torrent9-shaped definition" do
    test "with followredirect it follows a 302 on its own host and refuses a private address" do
      indexer = t9!()

      route(%{
        "t9.test" => fn conn, _query ->
          case conn.request_path do
            "/search/dune.html" -> {:redirect, 302, "/results/dune.html"}
            "/results/dune.html" -> torrent9_page(t9_rows(["Dune 2021"]))
            "/search/matrix.html" -> {:redirect, 302, "https://box.lan.test/matrix.html"}
          end
        end
      })

      assert {:ok, [_row], _report} = Native.search_movie_query("dune", [])
      assert [{_, "/search/dune.html", _}, {_, "/results/dune.html", _}] = requests()

      assert {[], outcomes} = search_answer(Native.search_movie_query("matrix", []))
      assert outcomes == %{indexer.id => {:failed, :forbidden_address}}
      # The private host got no request.
      assert [{"t9.test", "/search/matrix.html", _}] = requests()
    end

    test "more than five redirect hops fail the indexer" do
      indexer = t9!()

      route(%{
        "t9.test" => fn conn, _query ->
          hop = conn.request_path |> String.trim_leading("/hop/") |> Integer.parse()

          case hop do
            {n, ""} -> {:redirect, 302, "/hop/#{n + 1}"}
            :error -> {:redirect, 302, "/hop/1"}
          end
        end
      })

      assert {[], outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert outcomes == %{indexer.id => {:failed, :too_many_redirects}}
      # The first request and five hops.
      assert length(requests()) == 6
    end

    test "a base URL whose host resolves to a loopback address gets no request" do
      base = "https://t9.loopback.test/"
      indexer = t9!(&Map.put(&1, "links", [base]), base)
      route(%{"t9.loopback.test" => fn _conn, _query -> torrent9_page([]) end})

      assert {[], outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert outcomes == %{indexer.id => {:failed, :forbidden_address}}
      assert requests() == []

      # The positive control: the same definition on a public address is asked.
      :ok = Indexers.delete(nil, indexer.id, indexer.lock_version)
      t9!()
      route(%{"t9.test" => fn _conn, _query -> torrent9_page([]) end})
      assert {:ok, [], _report} = Native.search_movie_query("dune", [])
      assert [{"t9.test", _, _}] = requests()
    end

    test "a base URL whose host does not resolve gets no request" do
      base = "https://t9.nx.test/"
      indexer = t9!(&Map.put(&1, "links", [base]), base)

      assert {[], outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert outcomes == %{indexer.id => {:failed, :dns}}
      assert requests() == []
    end

    test "a search URL the definition builds that the request path refuses is a definition error" do
      indexer = t9!(&put_in(&1, ["search", "paths"], [%{"path" => "ftp://t9.test/"}]))

      assert {[], outcomes} = search_answer(Native.search_movie_query("dune", []))
      assert outcomes == %{indexer.id => {:failed, :definition_error}}
      assert requests() == []
    end

    test "a gzip body is read inflated up to the cap; another encoding or a broken gzip fails" do
      indexer = t9!()
      page = torrent9_page(t9_rows(["Dune 2021"]))
      # Inflates to one byte past the 2 MiB cap from a body far under it.
      bomb = :zlib.gzip(page <> "<!--" <> String.duplicate("x", 2_097_153) <> "-->")

      for {answer, outcome} <- [
            {fn conn -> encoded(conn, "gzip", :zlib.gzip(page)) end, :asked},
            {fn conn -> encoded(conn, "GZIP", :zlib.gzip(page)) end, :asked},
            {fn conn -> encoded(conn, "gzip", bomb) end, {:failed, :too_large}},
            {fn conn -> encoded(conn, "br", page) end, {:failed, :bad_response}},
            {fn conn -> encoded(conn, "gzip", "not gzip at all") end, {:failed, :bad_response}},
            {fn conn -> encoded(conn, "gzip", binary_part(:zlib.gzip(page), 0, 40)) end,
             {:failed, :bad_response}}
          ] do
        Repo.delete_all(IndexerStatus)
        route(%{"t9.test" => fn conn, _query -> answer.(conn) end})
        result = Native.search_movie_query("dune", [])

        case outcome do
          :asked ->
            assert {:ok, [row], report} = result
            assert row.title == "Dune 2021"
            assert outcomes(report) == %{indexer.id => :asked}

          failed ->
            assert {{[], outcomes}, ^failed} = {search_answer(result), failed}
            assert outcomes == %{indexer.id => failed}
        end
      end
    end
  end

  describe "a definition whose movie-search lists imdbid (#1632)" do
    setup do
      [nyaa] =
        setup!(
          [{"nyaa.yml", nyaa_like(&with_imdbid/1)}],
          [{"nyaa.yml", nyaa_base(), %{}}]
        )

      route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(frieren()) end})
      %{nyaa: nyaa}
    end

    test "an id that is not digits sends nothing, not the text in its place", %{nyaa: nyaa} do
      assert {[], outcomes} =
               search_answer(Native.search_movie("nm0000123", "Frieren 2023", []))

      assert outcomes == %{nyaa.id => {:not_asked, :caps}}
      assert requests() == []
    end
  end

  # Nyaa-shaped, with `imdbid` under movie-search and the id sent as the `imdb` input. A blank
  # input stays out, so a text query sends no `imdb`.
  defp with_imdbid(definition) do
    definition
    |> put_in(["caps", "modes", "movie-search"], ["q", "imdbid"])
    |> update_in(["search", "inputs"], fn %{values: values} ->
      obj(values ++ [{"imdb", "{{ .Query.IMDBID }}"}])
    end)
  end

  @secret "s3cr3t-Passkey+value"

  # A Nyaa-shaped definition with a `passkey` password setting sent as the `k` input, and a
  # `region` text setting.
  # Templates that read the passkey setting and render none of it. `Template` refuses an `if`
  # with no `else`.
  @names_passkey "{{ if .Config.passkey }}{{ .Result.magnet_page }}" <>
                   "{{ else }}{{ .Result.magnet_page }}{{ end }}"
  @names_passkey_blank "{{ if .Config.passkey }}{{ else }}{{ end }}"
  # The same templates reading `.Keywords`, for the control cases.
  @names_keywords String.replace(@names_passkey, ".Config.passkey", ".Keywords")
  @names_keywords_blank String.replace(@names_passkey_blank, ".Config.passkey", ".Keywords")

  defp with_passkey(definition),
    do: definition |> with_passkey_setting() |> with_input("k", "{{ .Config.passkey }}")

  # The passkey and region settings, with no template that reads them.
  defp with_passkey_setting(definition) do
    settings =
      definition["settings"] ++
        [
          %{"name" => "passkey", "type" => "password", "label" => "Passkey"},
          %{"name" => "region", "type" => "text", "label" => "Region", "default" => "eu"}
        ]

    Map.put(definition, "settings", settings)
  end

  defp with_input(definition, key, template) do
    update_in(definition, ["search", "inputs"], fn %{values: values} ->
      obj(values ++ [{key, template}])
    end)
  end

  describe "a secret setting" do
    test "a limit or a transport failure never carries the secret the stub saw" do
      [indexer] =
        setup!([{"nyaa.yml", nyaa_like(&with_passkey/1)}], [
          {"nyaa.yml", nyaa_base(), %{"passkey" => @secret}}
        ])

      for {answer, outcome} <- [
            {{429, "<html>slow down, #{@secret}</html>"},
             &match?({:failed, {:limit, %DateTime{}}}, &1)},
            {{:transport, :econnrefused}, &(&1 == {:failed, :connection_refused})}
          ] do
        # Each case starts with no backoff.
        Repo.delete_all(IndexerStatus)
        route(%{"nyaa.test" => fn _conn, _query -> answer end})

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            send(self(), {:answer, Native.search_tv_query("frieren", categories: [5070])})
          end)

        assert_received {:answer, answer}
        assert {[], outcomes} = search_answer(answer)
        assert outcome.(outcomes[indexer.id])

        # The positive control: the stub got the secret as the `k` input.
        assert [{"nyaa.test", "/", %{"k" => @secret}}] = requests()
        refute inspect(answer) =~ "s3cr3t"
        refute log =~ "s3cr3t"
      end
    end

    test "a URL that would carry the secret outside the credential hosts is not sent" do
      outside = fn definition ->
        definition
        |> with_passkey()
        |> put_in(["search", "paths"], [
          # A host the keywords fill: no credential host, since the definition cannot name it.
          %{
            "path" => "https://{{ .Keywords }}.mirror.test/",
            "inputs" => obj([{"q", "{{ .Keywords }}"}])
          }
        ])
      end

      [indexer, inside] =
        setup!(
          [{"nyaa.yml", nyaa_like(outside)}, {"other.yml", other_nyaa() |> with_passkey()}],
          [
            {"nyaa.yml", nyaa_base(), %{"passkey" => @secret}},
            {"other.yml", "https://other.test/", %{"passkey" => @secret}}
          ]
        )

      route(%{
        "frieren.mirror.test" => fn _conn, _query -> nyaa_page(frieren()) end,
        "other.test" => fn _conn, _query -> nyaa_page(frieren()) end
      })

      assert {:ok, _rows, report} = Native.search_tv_query("frieren", categories: [5070])
      assert outcomes(report) == %{indexer.id => {:failed, :secret_host}, inside.id => :asked}
      # Only the credential host got a request, with the secret.
      assert [{"other.test", "/", %{"k" => @secret}}] = requests()
    end

    test "a redirect that would carry the secret to another host is not followed" do
      redirecting = fn definition ->
        definition |> with_passkey() |> Map.put("followredirect", "true")
      end

      [indexer] =
        setup!([{"nyaa.yml", nyaa_like(redirecting)}], [
          {"nyaa.yml", nyaa_base(), %{"passkey" => @secret}}
        ])

      route(%{
        "nyaa.test" => fn _conn, _query ->
          {:redirect, 302, "https://elsewhere.test/?k=" <> URI.encode_www_form(@secret)}
        end
      })

      assert {[], outcomes} = search_answer(Native.search_tv_query("frieren", categories: [5070]))
      assert outcomes == %{indexer.id => {:failed, :secret_host}}
      assert [{"nyaa.test", "/", _query}] = requests()
    end

    # A Nyaa-shaped indexer with a stored passkey that no template reads, which follows redirects,
    # its search page redirecting to `location`.
    defp redirecting_to!(location, secret \\ @secret) do
      redirecting = fn definition ->
        definition |> with_passkey_setting() |> Map.put("followredirect", "true")
      end

      [indexer] =
        setup!([{"nyaa.yml", nyaa_like(redirecting)}], [
          {"nyaa.yml", nyaa_base(), %{"passkey" => secret}}
        ])

      route(%{
        "nyaa.test" => fn conn, _query ->
          if conn.request_path == "/",
            do: {:redirect, 302, location},
            else: nyaa_page(frieren())
        end,
        "elsewhere.test" => fn _conn, _query -> nyaa_page(frieren()) end
      })

      indexer
    end

    test "a redirect whose Location is not UTF-8 keeps the secret off other hosts" do
      indexer =
        redirecting_to!("https://elsewhere.test/caf\xe9?k=" <> URI.encode_www_form(@secret))

      assert {[], outcomes} = search_answer(Native.search_tv_query("frieren", categories: [5070]))
      assert outcomes == %{indexer.id => {:failed, :secret_host}}
      assert [{"nyaa.test", "/", _query}] = requests()
    end

    test "a lone non-UTF-8 byte before a capitalised secret does not hide it from the check" do
      # `String.downcase/1` leaves the character after a lone 0xC3 byte as it is.
      indexer = redirecting_to!("https://elsewhere.test/\xc3Hunter2-passkey", "Hunter2-passkey")

      assert {[], outcomes} = search_answer(Native.search_tv_query("frieren", categories: [5070]))
      assert outcomes == %{indexer.id => {:failed, :secret_host}}
      assert [{"nyaa.test", "/", _query}] = requests()
    end

    test "a redirect whose Location is not UTF-8 is followed on the indexer's own host" do
      indexer = redirecting_to!("https://nyaa.test/caf\xe9")

      assert {:ok, [_ | _], report} = Native.search_tv_query("frieren", categories: [5070])
      assert outcomes(report) == %{indexer.id => :asked}
    end

    test "a search template that transforms the secret still keeps its URL off other hosts" do
      # `re_replace` changes the value, so only the reference to the setting shows it.
      transformed = fn definition ->
        definition
        |> with_passkey_setting()
        |> with_input("k", ~S|{{ re_replace .Config.passkey "3" "e" }}|)
        |> put_in(["search", "paths"], [%{"path" => "https://{{ .Keywords }}.mirror.test/"}])
      end

      [indexer] =
        setup!([{"nyaa.yml", nyaa_like(transformed)}], [
          {"nyaa.yml", nyaa_base(), %{"passkey" => @secret}}
        ])

      route(%{"frieren.mirror.test" => fn _conn, _query -> nyaa_page(frieren()) end})

      assert {[], outcomes} = search_answer(Native.search_tv_query("frieren", categories: [5070]))
      assert outcomes == %{indexer.id => {:failed, :secret_host}}
      assert requests() == []
    end

    test "a URL holding the secret value is not sent off the credential hosts, though no template reads it" do
      secret = "s3cr3tpasskey"

      unread = fn definition ->
        definition
        |> with_passkey_setting()
        |> put_in(["search", "paths"], [
          %{
            "path" => "https://{{ .Keywords }}.mirror.test/",
            "inputs" => obj([{"q", "{{ .Keywords }}"}])
          }
        ])
      end

      [indexer] =
        setup!([{"nyaa.yml", nyaa_like(unread)}], [
          {"nyaa.yml", nyaa_base(), %{"passkey" => secret}}
        ])

      route(%{(secret <> ".mirror.test") => fn _conn, _query -> nyaa_page(frieren()) end})

      assert {[], outcomes} = search_answer(Native.search_tv_query(secret, categories: [5070]))
      assert outcomes == %{indexer.id => {:failed, :secret_host}}
      assert requests() == []
    end

    test "a row whose link holds the secret value the page sent is dropped" do
      # No field template reads the secret: only the value in the page's magnet shows it.
      [indexer] =
        setup!([{"nyaa.yml", nyaa_like(&with_passkey/1)}], [
          {"nyaa.yml", nyaa_base(), %{"passkey" => @secret}}
        ])

      [clean, echoed] = frieren(2)
      tracker = "&tr=" <> URI.encode_www_form("https://x.test/a?k=" <> @secret)
      echoed = %{echoed | magnet: echoed.magnet <> tracker}
      route(%{"nyaa.test" => fn _conn, _query -> nyaa_page([clean, echoed]) end})

      answer = Native.search_tv_query("frieren", categories: [5070])
      assert {[row], outcomes} = search_answer(answer)
      assert outcomes == %{indexer.id => :asked}
      assert row.download_url == clean.magnet
      refute inspect(answer) =~ "s3cr3t"
    end

    # One test per row, so outside trace mode each row's search runs under its own ExUnit
    # deadline (#2215).
    tracker = "&tr=https%3A%2F%2Fevil.test%2Fannounce%3Fk%3D"

    for {label, field, link, kept?} <- [
          {"a magnet with the secret", "magnet",
           "{{ .Result.magnet_page }}#{tracker}{{ .Config.passkey }}", false},
          {"a magnet with the secret transformed", "magnet",
           ~s|{{ .Result.magnet_page }}#{tracker}{{ re_replace .Config.passkey "3" "e" }}|,
           false},
          {"a magnet from a template that only names the secret", "magnet", @names_passkey,
           false},
          # Each other part of a field that renders `.Config`, each naming the secret alone.
          {"a magnet whose default names the secret", "magnet",
           %{
             "selector" => "td.none",
             "optional" => "true",
             "default" => @names_passkey
           }, false},
          {"a magnet whose case value names the secret", "magnet",
           %{
             "selector" => "td:nth-child(3)",
             "case" =>
               obj([
                 {~S|a[href^="magnet:?"]|, @names_passkey}
               ])
           }, false},
          {"a magnet whose filter argument names the secret", "magnet",
           %{
             "text" => "{{ .Result.magnet_page }}",
             "filters" => [%{"name" => "append", "args" => @names_passkey_blank}]
           }, false},
          # The controls. A tracker that holds no secret keeps its magnet, and so does each
          # `if` case above with `.Keywords` in place of the secret, so a template the engine
          # refuses turns them red too.
          {"a magnet with a tracker that holds no secret", "magnet",
           "{{ .Result.magnet_page }}#{tracker}x", true},
          {"a magnet that names no secret", "magnet", @names_keywords, true},
          {"a magnet whose default names no secret", "magnet",
           %{
             "selector" => "td.none",
             "optional" => "true",
             "default" => @names_keywords
           }, true},
          {"a magnet whose case value names no secret", "magnet",
           %{
             "selector" => "td:nth-child(3)",
             "case" => obj([{~S|a[href^="magnet:?"]|, @names_keywords}])
           }, true},
          {"a magnet whose filter argument names no secret", "magnet",
           %{
             "text" => "{{ .Result.magnet_page }}",
             "filters" => [%{"name" => "append", "args" => @names_keywords_blank}]
           }, true},
          # A host the keywords fill: a host the definition's text names is a credential host.
          {"a download link on another host", "download",
           "https://{{ .Keywords }}.mirror.test/dl?k={{ .Config.passkey }}", false},
          {"a download link on the credential host", "download",
           "https://nyaa.test/dl?k={{ .Config.passkey }}", true}
        ] do
      # A tag, not `unquote`: with `kept?` a literal, the type checker warns on the `if`s below.
      @tag leaky_row: {field, link, kept?}
      test "#{label}: the search answers #{if kept?, do: "one row", else: "no row"}", %{
        leaky_row: {field, link, kept?}
      } do
        leaky = fn definition ->
          definition
          |> with_passkey()
          |> update_in(["search", "fields"], fn %{values: values} ->
            {"magnet", page_magnet} = List.keyfind(values, "magnet", 0)

            values
            |> List.keydelete("magnet", 0)
            |> List.keydelete("download", 0)
            |> Kernel.++([{"magnet_page", page_magnet}, {field, spec(link)}])
            |> then(&if(field == "download", do: &1 ++ [{"magnet", page_magnet}], else: &1))
            |> obj()
          end)
        end

        [indexer] =
          setup!([{"nyaa.yml", nyaa_like(leaky)}], [
            {"nyaa.yml", nyaa_base(), %{"passkey" => @secret}}
          ])

        route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(frieren()) end})
        answer = Native.search_tv_query("frieren", categories: [5070])
        {rows, outcomes} = search_answer(answer)

        assert outcomes == %{indexer.id => :asked}
        assert length(rows) == if(kept?, do: 1, else: 0)
        if not kept?, do: refute(inspect(answer) =~ "s3cr3t")
      end
    end
  end

  # A field's text, or its whole spec.
  defp spec(%{} = spec), do: spec
  defp spec(text), do: %{"text" => text}

  # A pattern that hits `BoundedRegex`'s match limit on `@backtracks`, and none other.
  @limit_pattern "^(a+)+$"
  @backtracks String.duplicate("a", 30) <> "!"

  defp status(indexer), do: IndexerStatus.read([indexer])[indexer.id]

  # A stub `erl` for the parser worker, in place of the real one (`ParserWorker`'s moduledoc).
  defp erl_stub!(tmp, body) do
    path = Path.join(tmp, "erl")
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    ConfigCase.put_env(:parser_worker_erl, path)
  end

  describe "limits and the parser worker" do
    test "a keyword filter that hits the regex limit sends no request for that query" do
      limited_keywords = fn definition ->
        put_in(definition, ["search", "keywordsfilters"], [
          %{"name" => "re_replace", "args" => [@limit_pattern, "x"]}
        ])
      end

      [limited, other] =
        setup!(
          [{"nyaa.yml", nyaa_like(limited_keywords)}, {"other.yml", other_nyaa()}],
          [{"nyaa.yml", nyaa_base(), %{}}, {"other.yml", "https://other.test/", %{}}]
        )

      route(%{
        "nyaa.test" => fn _conn, _query -> nyaa_page(frieren()) end,
        "other.test" => fn _conn, _query -> nyaa_page(frieren()) end
      })

      assert {:ok, _rows, report} = Native.search_tv_query(@backtracks, categories: [5070])
      assert outcomes(report) == %{limited.id => {:failed, :regex_limit}, other.id => :asked}
      assert Enum.all?(requests(), &(elem(&1, 0) == "other.test"))
      assert status(limited).backoff == :none

      # The positive control: a query the pattern does not match is sent.
      assert {:ok, _rows, report} = Native.search_tv_query("frieren", categories: [5070])
      assert outcomes(report)[limited.id] == :asked
      assert Enum.any?(requests(), &(elem(&1, 0) == "nyaa.test"))
    end

    @tag :tmp_dir
    test "a worker that crashes on the page fails the indexer and starts a failure backoff", %{
      tmp_dir: tmp
    } do
      indexer = nyaa!()
      route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(frieren()) end})

      # The positive control: the real worker reads the page.
      assert {:ok, [_row], _report} = Native.search_tv_query("frieren", categories: [5070])

      erl_stub!(tmp, "exit 3")
      assert {[], outcomes} = search_answer(Native.search_tv_query("frieren", categories: [5070]))
      assert outcomes == %{indexer.id => {:failed, :parser_failed}}

      status = status(indexer)
      assert {status.backoff, status.last_failure} == {:failure, :parser_failed}
    end

    @tag :tmp_dir
    test "the search deadline kills a running worker: its OS process is gone once the call returns",
         %{tmp_dir: tmp} do
      indexer = nyaa!()
      route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(frieren()) end})

      # Native fixes the search's deadline at its start, so on a loaded host 1.5 s can pass
      # before the worker's stub records its pid. The search then runs again under 10 s (#1845).
      OsProcess.assert_deadline_kill(tmp, [1_500, 10_000], fn deadline_ms, stub ->
        ConfigCase.put_env(:parser_worker_erl, stub)
        ConfigCase.put_env(Native, clock: fn -> @now end, deadline_ms: deadline_ms)

        # A lone indexer the deadline cut reads as Native's retry 60 s later.
        assert Native.search_tv_query("frieren", categories: [5070]) ==
                 {:error, {:indexers_backing_off, DateTime.add(@now, 60, :second)}}
      end)

      # A deadline cut starts no backoff.
      assert status(indexer).backoff == :none
    end
  end

  # The Nyaa-shaped fields with the magnet read as an info hash instead.
  defp infohash_only(definition) do
    update_in(definition, ["search", "fields"], fn %{values: values} ->
      values =
        values
        |> List.keydelete("magnet", 0)
        |> Kernel.++([
          {"infohash",
           %{
             "selector" => ~S|td:nth-child(3) a[href^="magnet:?"]|,
             "attribute" => "href",
             "filters" => [%{"name" => "regexp", "args" => "btih:([0-9a-f]+)"}]
           }}
        ])

      obj(values)
    end)
  end

  describe "rows" do
    test "an info-hash-only row gets a magnet on a public definition and is dropped on a private one" do
      [hash] = Regex.run(~r/btih:([0-9a-f]+)/, hd(frieren()).magnet, capture: :all_but_first)
      route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(frieren()) end})

      public = nyaa!(&infohash_only/1)
      assert {:ok, [row], _report} = Native.search_tv_query("frieren", categories: [5070])

      assert row.download_url ==
               "magnet:?xt=urn:btih:#{hash}&dn=%5BGroup%5D+Frieren+-+01+%5B1080p%5D"

      :ok = Indexers.delete(nil, public.id, public.lock_version)
      nyaa!(&(&1 |> infohash_only() |> Map.put("type", "private")))
      assert {:ok, [], _report} = Native.search_tv_query("frieren", categories: [5070])
    end

    test "a row with a blank title, a title over 1,024 bytes or no link is dropped" do
      nyaa!()
      [fine, blank, long, linkless] = frieren(4)

      page = [
        fine,
        %{blank | title: "   "},
        %{long | title: String.duplicate("a", 1_025)},
        %{linkless | magnet: ""}
      ]

      route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(page) end})

      assert {:ok, [row], _report} = Native.search_tv_query("frieren", categories: [5070])
      assert row.title == fine.title

      # The positive control: a title of 1,024 bytes is kept.
      route(%{
        "nyaa.test" => fn _conn, _query ->
          nyaa_page([%{long | title: String.duplicate("a", 1_024)}])
        end
      })

      assert {:ok, [row], _report} = Native.search_tv_query("frieren", categories: [5070])
      assert byte_size(row.title) == 1_024
    end
  end

  describe "the running copy and the Test" do
    # #1679 builds every `download` key but `before.pathselector` and a custom
    # `before.queryseparator`, which no v11 definition sets.
    test "a copy that reads not supported is not asked and its Test sends nothing" do
      code = :download_before_pathselector

      path_selector = fn definition ->
        put_in(definition, ["download", "before"], %{
          "path" => "thanks.php",
          "pathselector" => %{"selector" => "a.thanks", "attribute" => "href"}
        })
      end

      [indexer] =
        setup!([{"t9.yml", torrent9_like(path_selector)}], [{"t9.yml", torrent9_base(), %{}}])

      route(%{"t9.test" => fn _conn, _query -> torrent9_page([]) end})

      assert {:ok, [], report} = Native.search_movie_query("dune", [])
      assert outcomes(report) == %{indexer.id => {:not_asked, {:not_supported, code}}}
      assert Native.test_indexer(indexer.id) == {:error, {:not_supported, code}}
      assert requests() == []
    end

    test "a copy the current loader has not checked is not asked until the boot re-check runs" do
      indexer = nyaa!()
      route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(frieren()) end})
      %{revision: revision} = Loader.fingerprint()

      sha = Cinder.DefinitionFixtures.blob_sha(bytes(nyaa_like()))

      {1, _} =
        Repo.update_all(from(r in LoadResult, where: r.blob_sha == ^sha),
          set: [revision: revision - 1]
        )

      assert {:ok, [], report} = Native.search_tv_query("frieren", categories: [5070])

      assert outcomes(report) == %{
               indexer.id => {:not_asked, {:not_supported, :definition_unchecked}}
             }

      assert requests() == []

      # The boot re-check: the stale copy is checked under the current fingerprint.
      assert [_copy] = stale = Definitions.stale_copies()
      :ok = stale |> Definitions.check_copies() |> Definitions.store_results()

      assert {:ok, [_row], report} = Native.search_tv_query("frieren", categories: [5070])
      assert outcomes(report) == %{indexer.id => :asked}
    end
  end
end
