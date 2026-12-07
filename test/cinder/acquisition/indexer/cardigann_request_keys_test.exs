defmodule Cinder.Acquisition.Indexer.CardigannRequestKeysTest do
  # The search request keys of #1679 (headers, `$raw`, POST paths and path categories),
  # through the real `Cinder.Acquisition.IndexerSource.Native`, on Nyaa-shaped definitions
  # written for Cinder (`Cinder.CardigannFixtures`), behind the `Cinder.CardigannStub` plug.
  #
  # Not async: Native's clock is Native's global config.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures

  alias Cinder.Acquisition.IndexerSource.{Native, Report}
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.ConfigCase

  @now ~U[2026-11-26 12:00:00Z]
  @key "k3y-Synthetic+value"

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp outcomes(%Report{indexers: indexers}),
    do: Map.new(indexers, fn {{"native", id}, %{outcome: outcome}} -> {id, outcome} end)

  defp search_answer({:ok, rows, report}), do: {rows, outcomes(report)}
  defp search_answer({:error, {:no_indexer_answered, report}}), do: {[], outcomes(report)}

  defp frieren(n \\ 1) do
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

  # Every request the stub received so far, with its headers, in order. Leaves the
  # `:cardigann_wire` messages for `wire/0`.
  defp sent do
    receive do
      {:cardigann_request, host, path, _query, headers} ->
        [%{host: host, path: path, headers: Map.new(headers)} | sent()]
    after
      0 -> []
    end
  end

  defp telemetry do
    receive do
      {:telemetry, event, measure, meta} -> [{event, measure, meta} | telemetry()]
    after
      0 -> []
    end
  end

  defp nyaa!(edit, secrets \\ %{}) do
    [indexer] = setup!([{"nyaa.yml", nyaa_like(edit)}], [{"nyaa.yml", nyaa_base(), secrets}])
    indexer
  end

  defp paths(definition, paths), do: put_in(definition, ["search", "paths"], paths)

  defp with_apikey(definition) do
    settings =
      definition["settings"] ++
        [%{"name" => "apikey", "type" => "password", "label" => "API key"}]

    Map.put(definition, "settings", settings)
  end

  defp headers(definition, headers),
    do: put_in(definition, ["search", "headers"], obj(headers))

  describe "search.headers" do
    test "each header's first value is rendered and sent to the own host, and dropped on a hop to another" do
      edit = fn definition ->
        definition
        |> with_apikey()
        |> Map.put("followredirect", "true")
        |> headers([
          {"Authorization", ["Bearer {{ .Config.apikey }}", "ignored"]},
          {"X-Search", ["{{ .Keywords }}"]},
          {"Content-Length", ["12"]},
          {"X-None", []}
        ])
        |> paths([%{"path" => "/", "inputs" => obj([{"q", "{{ .Keywords }}"}])}])
      end

      indexer = nyaa!(edit, %{"apikey" => @key})

      route(%{
        "nyaa.test" => fn conn, _query ->
          if conn.request_path == "/",
            do: {:redirect, 302, "https://elsewhere.test/results"},
            else: nyaa_page(frieren())
        end,
        "elsewhere.test" => fn _conn, _query -> nyaa_page(frieren()) end
      })

      assert {[_row], outcomes} =
               search_answer(Native.search_tv_query("frieren", categories: [5070]))

      assert outcomes == %{indexer.id => :asked}
      assert [own, other] = sent()
      assert own.host == "nyaa.test"
      assert own.headers["authorization"] == "Bearer " <> @key
      assert own.headers["x-search"] == "frieren"
      refute Map.has_key?(own.headers, "x-none")
      # Cinder writes its own framing headers: the definition's Content-Length is not sent.
      refute own.headers["content-length"] == "12"

      assert other.host == "elsewhere.test"
      refute Map.has_key?(other.headers, "authorization")
      refute Map.has_key?(other.headers, "x-search")
    end

    test "a header name that is not a token or a value with a line break sends nothing" do
      for header <- [{"Bad Name", ["x"]}, {"X-Split", ["a\r\nX-Other: b"]}, {"X-Utf8", ["é"]}] do
        Repo.delete_all(Cinder.Indexers.ConfiguredIndexer)
        indexer = nyaa!(&headers(&1, [header]))
        route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(frieren()) end})

        assert {[], outcomes} =
                 search_answer(Native.search_tv_query("frieren", categories: [5070]))

        assert outcomes == %{indexer.id => {:failed, :definition_error}}
        assert sent() == []
      end
    end

    test "a 429 that echoes the key and a transport failure leave no trace of it" do
      edit = fn definition ->
        definition
        |> with_apikey()
        |> headers([{"Authorization", ["Bearer {{ .Config.apikey }}"]}])
      end

      indexer = nyaa!(edit, %{"apikey" => @key})
      test_pid = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach_many(
        id,
        [[:cinder, :http, :request_task], [:cinder, :http, :request]],
        fn event, measure, meta, _config ->
          send(test_pid, {:telemetry, event, measure, meta})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      for {answer, outcome} <- [
            {{429, "<html>slow down, #{@key}</html>"},
             &match?({:failed, {:limit, %DateTime{}}}, &1)},
            {{:transport, :econnrefused}, &(&1 == {:failed, :connection_refused})}
          ] do
        Repo.delete_all(IndexerStatus)
        route(%{"nyaa.test" => fn _conn, _query -> answer end})

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            send(self(), {:answer, Native.search_tv_query("frieren", categories: [5070])})
          end)

        assert_received {:answer, answer}
        assert {[], outcomes} = search_answer(answer)
        assert outcome.(outcomes[indexer.id])

        # The positive control: the stub got the key in the header.
        assert [%{headers: %{"authorization" => "Bearer " <> @key}} | _] = sent()
        refute inspect(answer) =~ "k3y"
        refute log =~ "k3y"

        # Both request events fired, and neither carries the key.
        events = telemetry()
        assert Enum.any?(events, &match?({[:cinder, :http, :request_task], _, _}, &1))
        assert Enum.any?(events, &match?({[:cinder, :http, :request], _, _}, &1))
        refute inspect(events) =~ "k3y"
      end
    end
  end

  describe "POST paths" do
    test "a POST body holding the secret is not sent off the credential hosts" do
      edit = fn definition ->
        definition
        |> with_apikey()
        |> paths([
          %{
            "path" => "https://{{ .Keywords }}.mirror.test/",
            "method" => "post",
            "inputs" => obj([{"k", "{{ .Config.apikey }}"}])
          }
        ])
      end

      indexer = nyaa!(edit, %{"apikey" => @key})
      route(%{"frieren.mirror.test" => fn _conn, _query -> nyaa_page(frieren()) end})

      assert {[], outcomes} =
               search_answer(Native.search_tv_query("frieren", categories: [5070]))

      assert outcomes == %{indexer.id => {:failed, :secret_host}}
      assert wire() == []
    end
  end

  describe "a $raw value holding a secret" do
    test "is not sent off the credential hosts in its twice-encoded form" do
      secret = "p@ss word"

      edit = fn definition ->
        definition
        |> with_apikey()
        |> paths([
          # A host no credential host matches: its template leaves it unknown at load.
          %{
            "path" => "https://mirror{{ if .Keywords }}{{ else }}x{{ end }}.test/",
            "inputs" => obj([{"$raw", "kw={{ .Keywords }}"}])
          }
        ])
      end

      indexer = nyaa!(edit, %{"apikey" => secret})
      route(%{"mirror.test" => fn _conn, _query -> nyaa_page(frieren()) end})

      assert {[], outcomes} = search_answer(Native.search_tv_query(secret, categories: [5070]))
      assert outcomes == %{indexer.id => {:failed, :secret_host}}
      assert wire() == []
    end
  end

  describe "path categories" do
    defp category_paths(definition) do
      raw = "{{ range .Categories }}c={{.}}&{{end}}"

      paths(definition, [
        %{"path" => "/a", "categories" => ["1_2"], "inputs" => obj([{"$raw", raw}])},
        %{"path" => "/b", "categories" => ["!", "1_2"], "inputs" => obj([{"$raw", raw}])}
      ])
    end

    test "a path runs when the call's site ids meet its list, a \"!\" path when they do not" do
      indexer = nyaa!(&category_paths/1)
      route(%{"nyaa.test" => fn _conn, _query -> nyaa_page(frieren()) end})

      # TV/Anime maps to 1_0 and 1_2: only /a runs, with `.Categories` holding the meet.
      assert {:ok, _rows, _report} = Native.search_tv_query("frieren", categories: [5070])
      assert [{_, "GET", "/a", "f=0&c=0_0&s=id&o=desc&c=1_2", ""}] = wire()

      # Audio maps to 2_0 only: only /b runs, and its `.Categories` meets nothing.
      assert {:ok, _rows, report} = Native.search_tv_query("frieren", categories: [3000])
      assert outcomes(report) == %{indexer.id => :asked}
      assert [{_, "GET", "/b", "f=0&c=0_0&s=id&o=desc", ""}] = wire()
    end
  end
end
