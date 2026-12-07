defmodule Cinder.Acquisition.Indexer.CardigannGrabSecretHopsTest do
  # Which hop and which magnet of a Cardigann grab carry a secret by reference (#1854): the one
  # whose own template names a secret setting, never the whole grab. Through the real
  # `Cinder.Acquisition.IndexerSource.Native` `fetch_download/3`, on Torrent9-shaped definitions
  # (`Cinder.CardigannFixtures`) behind the `Cinder.CardigannStub` plug, `t9.test` the only
  # credential host and `cdn.test` another host.
  #
  # Not async: Native's clock and the FlareSolverr URL setting are global.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.ConfigCase
  alias Cinder.Indexers.FlareSolverrUrl
  alias Cinder.TorrentFixture

  @now ~U[2026-12-03 12:00:00Z]
  @hash String.duplicate("ab", 20)
  @magnet "magnet:?xt=urn:btih:#{@hash}&dn=Movie"
  @fs "http://flaresolverr.lan:8191"
  @ua "Mozilla/5.0 (X11; Linux x86_64) SecretHopsTest"

  # A filter that turns `hunter2` into a form the secret value check does not read, so only a
  # template's reference to the setting can make its output carry the secret.
  @masked [%{"name" => "re_replace", "args" => ["hunter", "hun-ter"]}]
  @names_password [%{"name" => "append", "args" => "?k={{ .Config.password }}"} | @masked]
  @masked_password ~S|{{ re_replace .Config.password "hunter" "hun-ter" }}|
  # A `before` URL on the grab link's host. A full URL the definition writes out would make its
  # host a credential host (`Cinder.Indexers.Definitions.CredentialHosts`), so the other host
  # comes from the link.
  @link_host "{{ .DownloadUri.Scheme }}://{{ .DownloadUri.Host }}/thanks.php"

  # The passkey link: `a.dl` with the password appended, as is.
  @passkey_link %{
    "selector" => "a.dl",
    "attribute" => "href",
    "filters" => [%{"name" => "append", "args" => "?k={{ .Config.password }}"}]
  }
  @plain_link %{"selector" => "a.dl", "attribute" => "href"}
  @magnet_selector %{"selector" => ~S|a.m[href^="magnet:?"]|, "attribute" => "href"}
  @masked_magnet Map.put(@magnet_selector, "filters", [
                   %{"name" => "append", "args" => "&x={{ .Config.password }}"} | @masked
                 ])
  @masked_link Map.put(@plain_link, "filters", @names_password)
  # `ebookbay.yml`'s infohash block, its title on a plain `h1`.
  @infohash_block %{
    "hash" => %{
      "selector" => ~S|td:contains("Info Hash:") ~ td|,
      "filters" => [%{"name" => "regexp", "args" => "([A-F|a-f|0-9]{40})"}]
    },
    "title" => %{"selector" => "h1"}
  }

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp grab(indexer, link \\ "https://t9.test/torrent/1") do
    Native.fetch_download(link, nil,
      max_bytes: 1024 * 1024,
      error_tag: :torrent_fetch_status,
      allow_magnet: true,
      indexer_source: "native",
      indexer_id: indexer.id,
      credentials_version: indexer.credentials_version
    )
  end

  # A Torrent9-shaped indexer with a `password` setting holding `hunter2`, after `edit`.
  defp t9!(edit, overrides \\ %{}) do
    definition = torrent9_like(&(&1 |> with_password() |> edit.()))

    [indexer] =
      setup!([{"t9.yml", definition}], [
        {"t9.yml", torrent9_base(), secret(), overrides}
      ])

    indexer
  end

  # One such indexer per edit, each on a definition file of its own, set up together.
  defp t9s!(edits) do
    files =
      for {edit, index} <- Enum.with_index(edits) do
        edit = fn definition ->
          definition |> with_password() |> edit.() |> Map.put("id", "cindertestt9n#{index}")
        end

        {"t9n#{index}.yml", torrent9_like(edit)}
      end

    setup!(files, for({name, _definition} <- files, do: {name, torrent9_base(), secret()}))
  end

  defp secret, do: %{"password" => "hunter2"}

  defp with_password(definition) do
    Map.update!(definition, "settings", fn settings ->
      settings ++ [%{"name" => "password", "type" => "password", "label" => "Password"}]
    end)
  end

  defp download(definition, block), do: Map.put(definition, "download", block)
  defp selectors(definition, selectors), do: download(definition, %{"selectors" => selectors})

  # The row fields name the password, masked: a row's link carries it by reference.
  defp fields_name_password(definition) do
    update_in(definition, ["search", "fields"], fn %Jason.OrderedObject{values: values} ->
      download = %{
        "selector" => "td:nth-child(1) a",
        "attribute" => "href",
        "filters" => @names_password
      }

      %Jason.OrderedObject{values: List.keyreplace(values, "download", 0, {"download", download})}
    end)
  end

  defp hosts, do: Enum.map(requests(), &elem(&1, 0))

  defp page(parts) do
    magnet = if parts[:magnet], do: ~s(<a class="m" href="#{parts[:magnet]}">Magnet</a>)
    link = if parts[:link], do: ~s(<a class="dl" href="#{parts[:link]}">Get it</a>)
    "<!doctype html><html><body><h1>Details</h1>#{magnet}#{link}</body></html>"
  end

  defp hash_page(title) do
    """
    <html><body><h1>#{title}</h1>
    <table><tr><td>Info Hash:</td><td>#{@hash}</td></tr></table></body></html>
    """
  end

  describe "a redirect is checked by its own text" do
    test "a passkey link's 302 to another host with no secret is followed" do
      indexer = t9!(&selectors(&1, [@passkey_link]))
      torrent = TorrentFixture.minimal()

      route(%{
        "t9.test" => fn conn, _query ->
          case conn.request_path do
            "/torrent/1" -> page(link: "https://t9.test/dl/x.torrent")
            "/dl/x.torrent" -> {:redirect, 302, "https://cdn.test/f/x.torrent"}
          end
        end,
        "cdn.test" => fn _conn, _query -> {200, torrent} end
      })

      assert grab(indexer) == {:ok, torrent}

      assert requests() == [
               {"t9.test", "/torrent/1", %{}},
               {"t9.test", "/dl/x.torrent", %{"k" => "hunter2"}},
               {"cdn.test", "/f/x.torrent", %{}}
             ]
    end

    test "a passkey link's scheme-relative 302 to another host with no secret is followed" do
      indexer = t9!(&selectors(&1, [@passkey_link]))
      torrent = TorrentFixture.minimal()

      route(%{
        "t9.test" => fn conn, _query ->
          case conn.request_path do
            "/torrent/1" -> page(link: "https://t9.test/dl/x.torrent")
            "/dl/x.torrent" -> {:redirect, 302, "//cdn.test/f/x.torrent"}
          end
        end,
        "cdn.test" => fn _conn, _query -> {200, torrent} end
      })

      assert grab(indexer) == {:ok, torrent}
      assert hosts() == ["t9.test", "t9.test", "cdn.test"]
    end

    test "a passkey link's 302 to a scheme with no host is :missing_host" do
      indexer = t9!(&selectors(&1, [@passkey_link]))

      route(%{
        "t9.test" => fn conn, _query ->
          case conn.request_path do
            "/torrent/1" -> page(link: "https://t9.test/dl/x.torrent")
            "/dl/x.torrent" -> {:redirect, 302, "https:/f/x.torrent"}
            other -> {404, other}
          end
        end
      })

      assert grab(indexer) == {:error, :missing_host}
      assert hosts() == ["t9.test", "t9.test"]
    end

    test "a passkey link's 302 to another host holding the password is never followed" do
      indexer = t9!(&selectors(&1, [@passkey_link]))

      route(%{
        "t9.test" => fn conn, _query ->
          case conn.request_path do
            "/torrent/1" -> page(link: "https://t9.test/dl/x.torrent")
            "/dl/x.torrent" -> {:redirect, 302, "https://cdn.test/f/x.torrent?k=hunter2"}
          end
        end,
        "cdn.test" => fn _conn, _query -> flunk("the password left the credential hosts") end
      })

      assert grab(indexer) == {:error, {:cardigann_grab, :secret_host}}
      assert hosts() == ["t9.test", "t9.test"]
    end
  end

  describe "a selector's own templates" do
    test "a link goes to another host only while its selector names no secret" do
      torrent = TorrentFixture.minimal()

      [plain, masked] =
        t9s!([
          &selectors(&1, [@plain_link, @masked_magnet]),
          &selectors(&1, [@masked_link, @magnet_selector])
        ])

      route(%{
        "t9.test" => fn _conn, _query ->
          page(magnet: @magnet, link: "https://cdn.test/dl/x.torrent")
        end,
        "cdn.test" => fn _conn, _query -> {200, torrent} end
      })

      assert grab(plain) == {:ok, torrent}
      assert hosts() == ["t9.test", "cdn.test"]

      assert grab(masked) == {:error, {:cardigann_grab, :secret_host}}
      assert hosts() == ["t9.test"]
    end
  end

  describe "a template that names the password in its own text" do
    # Renders to nothing and to the same text, so only the reference to the setting counts.
    @names_nothing "{{ if .Config.password }}{{ else }}{{ end }}"

    test "an infohash hash filter that names the password makes its magnet :secret_host" do
      named_hash =
        update_in(
          @infohash_block,
          ["hash", "filters"],
          &(&1 ++ [%{"name" => "append", "args" => @names_nothing}])
        )

      [masked, plain] =
        t9s!([
          &download(&1, %{"infohash" => named_hash}),
          &download(&1, %{"infohash" => @infohash_block})
        ])

      route(%{"t9.test" => fn _conn, _query -> hash_page("Dune") end})

      assert grab(masked) == {:error, {:cardigann_grab, :secret_host}}
      assert grab(plain) == {:magnet, "magnet:?xt=urn:btih:#{@hash}&dn=Dune"}
    end
  end

  describe "a selector's place" do
    test "a link reads its own selector's reference, whatever selector came before it" do
      torrent = TorrentFixture.minimal()

      # Each first selector finds nothing on the page, so the second gives the link.
      [masked_second, plain_second] =
        t9s!([
          &selectors(&1, [@magnet_selector, @masked_link]),
          &selectors(&1, [@masked_magnet, @plain_link])
        ])

      route(%{
        "t9.test" => fn _conn, _query -> page(link: "https://cdn.test/dl/x.torrent") end,
        "cdn.test" => fn _conn, _query -> {200, torrent} end
      })

      assert grab(masked_second) == {:error, {:cardigann_grab, :secret_host}}
      assert hosts() == ["t9.test"]

      assert grab(plain_second) == {:ok, torrent}
      assert hosts() == ["t9.test", "cdn.test"]
    end
  end

  describe "the grab's link" do
    test "a details page on another host is fetched while only a selector names the password" do
      indexer = t9!(&selectors(&1, [@magnet_selector, @masked_link]))
      route(%{"cdn.test" => fn _conn, _query -> page(magnet: @magnet) end})

      assert grab(indexer, "https://cdn.test/torrent/1") == {:magnet, @magnet}
      assert requests() == [{"cdn.test", "/torrent/1", %{}}]
    end

    test "the plain link goes to another host while only before names the password" do
      torrent = TorrentFixture.minimal()

      before = %{"before" => %{"path" => "thanks.php", "inputs" => %{"p" => @masked_password}}}

      [before_only, with_fields] =
        t9s!([&download(&1, before), &(&1 |> fields_name_password() |> download(before))])

      route(%{
        "t9.test" => fn _conn, _query -> "<html></html>" end,
        "cdn.test" => fn _conn, _query -> {200, torrent} end
      })

      assert grab(before_only, "https://cdn.test/dl/x.torrent") == {:ok, torrent}
      assert hosts() == ["t9.test", "cdn.test"]

      assert grab(with_fields, "https://cdn.test/dl/x.torrent") ==
               {:error, {:cardigann_grab, :secret_host}}

      assert hosts() == ["t9.test"]
    end
  end

  describe "download.before" do
    test "a before request whose path or input names the password is never sent off-site" do
      indexers =
        t9s!([
          &download(&1, %{"before" => %{"path" => @link_host <> "?p=" <> @masked_password}}),
          &download(&1, %{
            "before" => %{"path" => @link_host, "inputs" => %{"p" => @masked_password}}
          })
        ])

      route(%{"cdn.test" => fn _conn, _query -> flunk("the before request left") end})

      for indexer <- indexers do
        assert grab(indexer, "https://cdn.test/torrent/1") ==
                 {:error, {:cardigann_grab, :secret_host}}

        assert requests() == []
      end
    end

    test "a before request naming no secret goes to another host while a selector names one" do
      indexer =
        t9!(
          &download(&1, %{
            "before" => %{"path" => @link_host, "inputs" => %{"id" => "7"}},
            "selectors" => [@magnet_selector, @masked_link]
          })
        )

      route(%{
        "cdn.test" => fn conn, _query ->
          if conn.request_path == "/thanks.php", do: "<html></html>", else: page(magnet: @magnet)
        end
      })

      assert grab(indexer, "https://cdn.test/torrent/1") == {:magnet, @magnet}

      assert requests() == [
               {"cdn.test", "/thanks.php", %{"id" => "7"}},
               {"cdn.test", "/torrent/1", %{}}
             ]
    end

    test "a POST whose input names the password drops the reference with its body on a 303" do
      indexer =
        t9!(
          &download(&1, %{
            "before" => %{
              "path" => "thanks.php",
              "method" => "post",
              "inputs" => %{"p" => @masked_password}
            }
          })
        )

      torrent = TorrentFixture.minimal()

      route(%{
        "t9.test" => fn conn, _query ->
          case conn.request_path do
            "/thanks.php" -> {:redirect, 303, "https://cdn.test/done"}
            "/torrent/1" -> {200, torrent}
          end
        end,
        "cdn.test" => fn _conn, _query -> "<html></html>" end
      })

      assert grab(indexer) == {:ok, torrent}

      assert [
               {"t9.test", "POST", "/thanks.php", "", "p=hun-ter2"},
               {"cdn.test", "GET", "/done", "", ""},
               {"t9.test", "GET", "/torrent/1", "", ""}
             ] = wire()
    end
  end

  describe "FlareSolverr" do
    defp cleared?(conn, clearance) do
      cookies = conn |> Plug.Conn.get_req_header("cookie") |> Enum.join("; ")
      cookies =~ "cf_clearance=" <> clearance
    end

    defp challenge(conn) do
      conn
      |> Plug.Conn.put_resp_header("server", "cloudflare")
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(403, "<html><head><title>Just a moment...</title></head></html>")
    end

    # Each solve hands back the clearance `clear-<n>`, the n-th, and sends the test its payload.
    defp solves do
      test_pid = self()
      {:ok, count} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(Cinder.FlareSolverrStub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:flaresolverr, Jason.decode!(body)})
        n = Agent.get_and_update(count, &{&1 + 1, &1 + 1})

        Req.Test.json(conn, %{
          "status" => "ok",
          "message" => "Challenge solved!",
          "solution" => %{
            "url" => "https://t9.test/",
            "status" => 200,
            "cookies" => [
              %{"name" => "cf_clearance", "value" => "clear-#{n}", "domain" => ".t9.test"}
            ],
            "userAgent" => @ua,
            "response" => "<html></html>"
          }
        })
      end)
    end

    defp calls do
      receive do
        {:flaresolverr, payload} -> [payload | calls()]
      after
        0 -> []
      end
    end

    # The body held the reference, not the URL, so a relative Location keeps none.
    test "a relative 303 from a POST whose input names the password solves on its own URL" do
      :ok = FlareSolverrUrl.put(@fs)

      before = %{
        "path" => "thanks.php",
        "method" => "post",
        "inputs" => %{"p" => @masked_password}
      }

      indexer = t9!(&download(&1, %{"before" => before}), %{flaresolverr: true})
      torrent = TorrentFixture.minimal()

      route(%{
        "t9.test" => fn conn, _query ->
          case conn.request_path do
            "/thanks.php" -> {:redirect, 303, "/done"}
            "/done" -> if cleared?(conn, "clear-1"), do: "<html></html>", else: challenge(conn)
            "/torrent/1" -> {200, torrent}
          end
        end
      })

      solves()

      assert grab(indexer) == {:ok, torrent}
      assert [%{"cmd" => "request.get", "url" => "https://t9.test/done"}] = calls()
    end
  end
end
