defmodule Cinder.Acquisition.Indexer.CardigannPublicLoginFormTest do
  # #1855: a Cardigann indexer with no credentials, no `login` block and no stored secret value,
  # whose pages carry a login form in a sidebar. Each grab path answers what it answers for the
  # same page without the form, and records nothing more. The grabs run through the real
  # `Cinder.Acquisition.IndexerSource.Native` `fetch_download/3`, behind the
  # `Cinder.CardigannStub` plug, with a real parser worker.
  #
  # Not async: Native's clock is global.
  use Cinder.DataCase, async: false

  import Cinder.CardigannFixtures
  import Ecto.Query

  alias Cinder.Acquisition.IndexerSource.Native
  alias Cinder.Acquisition.IndexerSource.Native.IndexerStatus
  alias Cinder.ConfigCase
  alias Cinder.Indexers.{ConfiguredIndexer, Secrets}

  @now ~U[2026-11-26 12:00:00Z]
  @hash String.duplicate("ab", 20)
  @magnet "magnet:?xt=urn:btih:#{@hash}&dn=Movie"
  @details "https://t9.test/torrent/1"
  @form ~s(<aside><form action="/login" method="post"><input name="u">) <>
          ~s(<input type="password" name="p"></form></aside>)

  @link_selector %{"selector" => "a.dl", "attribute" => "href"}

  # `ebookbay.yml`'s infohash block, as `CardigannDownloadKeysTest` copies it.
  @infohash %{
    "hash" => %{
      "selector" => ~S|td:contains("Info Hash:") ~ td|,
      "filters" => [%{"name" => "regexp", "args" => "([A-F|a-f|0-9]{40})"}]
    },
    "title" => %{"selector" => "h1", "filters" => [%{"name" => "trim"}]}
  }

  setup do
    ConfigCase.put_env(Native, clock: fn -> @now end)
    :ok
  end

  defp grab(indexer, link \\ @details) do
    Native.fetch_download(link, nil,
      max_bytes: 1024 * 1024,
      error_tag: :torrent_fetch_status,
      allow_magnet: true,
      indexer_source: "native",
      indexer_id: indexer.id,
      credentials_version: indexer.credentials_version
    )
  end

  defp t9!(edit \\ & &1, secrets \\ %{}) do
    [indexer] = setup!([{"t9.yml", torrent9_like(edit)}], [{"t9.yml", torrent9_base(), secrets}])
    indexer
  end

  defp selectors(definition, selectors),
    do: put_in(definition, ["download", "selectors"], selectors)

  defp test_link(definition, on?),
    do: Map.put(definition, "testlinktorrent", if(on?, do: "true", else: "false"))

  defp download(definition, block), do: Map.put(definition, "download", block)

  defp with_setting(definition, setting),
    do: Map.update!(definition, "settings", &(&1 ++ [setting]))

  # A details page with the selector link `/dl/x.torrent`, which answers a page with no torrent;
  # `extra` goes on both pages.
  defp link_routes(extra) do
    %{
      "t9.test" => fn conn, _query ->
        if conn.request_path == "/torrent/1",
          do: torrent9_details(link: "/dl/x.torrent", extra: extra),
          else: page("<p>removed</p>" <> extra)
      end
    }
  end

  defp page(body), do: {200, "text/html", "<!doctype html><html><body>#{body}</body></html>"}

  # What the indexer's backoff state holds after a grab.
  defp recorded(indexer) do
    status = IndexerStatus.read([indexer])[indexer.id]
    Map.take(status, [:backoff, :level, :last_failure, :credentials_rejected])
  end

  # The grab's answer and what it recorded, for the pages without the form and then with it:
  # `routes` takes the text each page adds, "" or the form.
  defp without_and_with(indexer, routes, link \\ @details) do
    for extra <- ["", @form] do
      Repo.delete_all(IndexerStatus)
      route(routes.(extra))
      answer = grab(indexer, link)
      {answer, recorded(indexer)}
    end
  end

  defp nothing_recorded,
    do: %{backoff: :none, level: 0, last_failure: nil, credentials_rejected: false}

  describe "an indexer with no credentials and a sidebar login form" do
    test "a details page with no link is the no-link tag" do
      indexer = t9!()

      routes = fn extra ->
        %{"t9.test" => fn _conn, _query -> page("<h1>gone</h1>" <> extra) end}
      end

      assert [without, with] = without_and_with(indexer, routes)
      assert without == {{:error, {:cardigann_grab, :no_link}}, nothing_recorded()}
      assert with == without
    end

    test "a selector link that answers the page reads as a challenge page with testlinktorrent off" do
      indexer = t9!(&(&1 |> selectors([@link_selector]) |> test_link(false)))

      assert [without, with] = without_and_with(indexer, &link_routes/1)
      assert {{:error, :challenge_page}, %{last_failure: :challenge}} = without
      assert with == without
    end

    test "a selector link that answers the page moves on to the no-link tag with testlinktorrent on" do
      indexer = t9!(&(&1 |> selectors([@link_selector]) |> test_link(true)))

      assert [without, with] = without_and_with(indexer, &link_routes/1)
      assert without == {{:error, {:cardigann_grab, :no_link}}, nothing_recorded()}
      assert with == without
    end

    test "a before answer that is the page is passed over, and the details page's magnet wins" do
      indexer = t9!(&put_in(&1, ["download", "before"], %{"path" => "thanks.php"}))

      routes = fn extra ->
        %{
          "t9.test" => fn conn, _query ->
            if conn.request_path == "/thanks.php",
              do: page("<p>thanks</p>" <> extra),
              else: torrent9_details(link: @magnet, extra: extra)
          end
        }
      end

      assert [without, with] = without_and_with(indexer, routes)
      assert without == {{:magnet, @magnet}, nothing_recorded()}
      assert with == without
    end

    test "an infohash block on a page with no hash is the infohash-not-found tag" do
      indexer = t9!(&download(&1, %{"infohash" => @infohash}))

      routes = fn extra ->
        %{"t9.test" => fn _conn, _query -> page("<h1>Dune</h1>" <> extra) end}
      end

      assert [without, with] = without_and_with(indexer, routes)
      assert without == {{:error, {:cardigann_grab, :infohash_not_found}}, nothing_recorded()}
      assert with == without
    end

    test "with no download block, a link that answers the page reads as a challenge page" do
      indexer = t9!(&without_download/1)

      routes = fn extra ->
        %{"t9.test" => fn _conn, _query -> page("<p>gone</p>" <> extra) end}
      end

      assert [without, with] = without_and_with(indexer, routes)
      assert {{:error, :challenge_page}, %{last_failure: :challenge}} = without
      assert with == without
    end
  end

  describe "the login sign that stays" do
    # A 403 with a password input stays the login sign on an indexer with no credentials.
    @forbidden {403, "text/html", "<html><body>" <> @form <> "</body></html>"}

    test "a details page that answers 403 with the form is rejected credentials" do
      indexer = t9!()
      route(%{"t9.test" => fn _conn, _query -> @forbidden end})

      assert grab(indexer) == {:error, :indexer_auth_failed}
      assert %{last_failure: :rejected_credentials} = recorded(indexer)
    end

    test "a before answer of 403 with the form is rejected credentials, with no details request" do
      indexer = t9!(&put_in(&1, ["download", "before"], %{"path" => "thanks.php"}))

      route(%{
        "t9.test" => fn conn, _query ->
          if conn.request_path == "/thanks.php",
            do: @forbidden,
            else: torrent9_details(link: @magnet)
        end
      })

      assert grab(indexer) == {:error, :indexer_auth_failed}
      assert %{last_failure: :rejected_credentials} = recorded(indexer)
      assert [{"t9.test", "/thanks.php", _query}] = requests()
    end

    test "a redirect to the site's login path stays rejected credentials" do
      indexer = t9!()
      route(%{"t9.test" => fn _conn, _query -> {:redirect, 302, "https://t9.test/login"} end})

      assert grab(indexer) == {:error, :indexer_auth_failed}
      assert %{last_failure: :rejected_credentials} = recorded(indexer)
    end
  end

  describe "a secret setting" do
    @password %{"name" => "password", "type" => "password", "label" => "Password"}
    @token %{"name" => "token", "type" => "text", "label" => "Token", "default" => "none"}

    defp sealed!(indexer, secrets) do
      {1, _} =
        Repo.update_all(from(c in ConfiguredIndexer, where: c.id == ^indexer.id),
          set: [secrets_ciphertext: Secrets.seal(indexer.id, secrets)]
        )

      :ok
    end

    # The no-link details page with the form, on a definition with no `login` block whose secret
    # setting holds `stored`: the login sign reads only for a value that is not blank and differs
    # from the setting's default.
    for {kind, setting, stored, answer, last_failure} <- [
          {"a password left out", @password, %{}, {:error, {:cardigann_grab, :no_link}}, nil},
          {"a blank password", @password, %{"password" => " "},
           {:error, {:cardigann_grab, :no_link}}, nil},
          {"a text setting at its default", @token, %{"token" => "none"},
           {:error, {:cardigann_grab, :no_link}}, nil},
          {"a stored password", @password, %{"password" => "hunter2"},
           {:error, :indexer_auth_failed}, :rejected_credentials},
          {"a stored text value", @token, %{"token" => "hunter2"}, {:error, :indexer_auth_failed},
           :rejected_credentials}
        ] do
      test "with #{kind}, the form on a no-link details page reads #{inspect(answer)}" do
        indexer = t9!(&with_setting(&1, unquote(Macro.escape(setting))))
        sealed!(indexer, unquote(Macro.escape(stored)))
        route(%{"t9.test" => fn _conn, _query -> page("<h1>gone</h1>" <> @form) end})

        assert grab(indexer) == unquote(Macro.escape(answer))
        assert recorded(indexer).last_failure == unquote(last_failure)
      end
    end
  end
end
