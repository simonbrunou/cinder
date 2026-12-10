defmodule Cinder.Download.Client.DownloadCheckTest do
  # The body check every download-link fetch runs before a client sees the bytes (#1658), through
  # `Fetch.bytes/3`, the Prowlarr source's `fetch_download/3`. The answer comes from a `Req.Test`
  # stub, and the trust in the answer's host from `Fetch` itself: the release's source origin is
  # `@origin`, and `other.example` is another host.
  use ExUnit.Case, async: true

  # 12 tests here start parser workers, one after another within a test, each worker under
  # `DownloadCheck`'s default `:login_deadline_ms` of 30,000 ms. Six start three to seven, so their
  # deadlines add up past ExUnit's 60 s default. The worst, "a password input is read in any case,
  # after other tags and inputs, to its tag's end", starts one per page: seven, 210 s. A worker
  # start that finds no paths kept, such as the VM's first, also asks the code server for them
  # under no deadline (`ParserWorker.system_paths/0`). On a loaded host that test ran out the 60 s
  # default with its stack in such a call (#2067). 300 s is headroom over the 210 s, not a bound a
  # loaded host cannot miss.
  @moduletag timeout: 300_000

  alias Cinder.Download.Client.DownloadCheck
  alias Cinder.Download.Client.Fetch
  alias Cinder.NzbFixture

  @origin "https://indexer.example"
  @link "https://indexer.example/getnzb/1?id=9"
  @stub Cinder.DownloadCheckStub
  @max_bytes 64 * 1024

  defp fetch(link \\ @link, opts \\ []) do
    Fetch.bytes(
      link,
      @origin,
      Keyword.merge(
        [
          max_bytes: @max_bytes,
          error_tag: :nzb_fetch_status,
          plug: {Req.Test, @stub},
          resolver: fn _host -> {:ok, [{93, 184, 216, 34}]} end
        ],
        opts
      )
    )
  end

  # Answers each path the test names; any other path fails the test. A hop off the source origin
  # reaches its validated address, so the stub sees that address as the host, not the name.
  defp serve(routes) do
    Req.Test.stub(@stub, fn conn ->
      case Map.fetch(routes, conn.request_path) do
        {:ok, respond} -> respond.(conn)
        :error -> flunk("unexpected request #{conn.host}#{conn.request_path}")
      end
    end)
  end

  defp answer(status, body, headers \\ []) do
    fn conn ->
      headers
      |> Enum.reduce(conn, fn {name, value}, conn ->
        Plug.Conn.put_resp_header(conn, name, value)
      end)
      |> Plug.Conn.send_resp(status, body)
    end
  end

  defp redirect_to(location), do: answer(302, "", [{"location", location}])

  defp error_body(code, description),
    do:
      ~s(<?xml version="1.0" encoding="UTF-8"?>\n<error code="#{code}" description="#{description}"/>)

  # The answer parser's 4 MiB, `Indexer.max_response_bytes/0`.
  @cut 4 * 1024 * 1024

  # `body` followed by 4 MiB of blank space, so the whole is past the parser's 4 MiB.
  defp padded(body), do: body <> :binary.copy(" ", @cut)

  defp from_source(status, body, headers \\ []),
    do: serve(%{"/getnzb/1" => answer(status, body, headers)})

  # The same answer from another host, reached through the source's cross-origin redirect.
  defp from_other_host(status, body, headers \\ []) do
    serve(%{
      "/getnzb/1" => redirect_to("https://other.example/file"),
      "/file" => answer(status, body, headers)
    })
  end

  describe "a recognised file" do
    # RFC 1952: a gzip file is a series of members, each inflated after the one before.
    test "a gzip body of two members reaches the client as both, under one cap" do
      {first, second} = String.split_at(NzbFixture.minimal(), 40)
      from_source(200, :zlib.gzip(first) <> :zlib.gzip(second))
      assert fetch() == {:ok, NzbFixture.minimal()}

      half = div(@max_bytes, 2) + 1
      {first, second} = String.split_at(NzbFixture.padded(2 * half), half)
      from_source(200, :zlib.gzip(first) <> :zlib.gzip(second))
      assert fetch() == {:error, :response_too_large}
    end

    # The first member holds a whole NZB, so it alone would read as one.
    test "a gzip body whose second member is cut short is no file" do
      cut = binary_part(:zlib.gzip("\n"), 0, 12)
      from_source(200, :zlib.gzip(NzbFixture.minimal()) <> cut)
      assert fetch() == {:error, :bad_download_file}
    end
  end

  defp check(body) do
    answer = %{status: 200, headers: %{}, body: body, url: URI.parse(@link), trusted: true}

    DownloadCheck.check({:ok, answer},
      max_bytes: 20 * 1024 * 1024,
      error_tag: :nzb_fetch_status
    )
  end

  # A regex that backtracked over a body of 5 MiB or more raised `SystemLimitError` here.
  describe "bodies near the 20 MiB cap that a tag or comment spans" do
    test "each gives its answer" do
      fill = :binary.copy("a", 20 * 1024 * 1024 - 1024)
      fill_space = :binary.copy(" ", 20 * 1024 * 1024 - 1024)
      page = "<!DOCTYPE html><html><body>"

      doctype =
        ~s(<!DOCTYPE nzb PUBLIC "-//newzBin//DTD NZB 1.1//EN" "http://www.newzbin.com/DTD/nzb/nzb-1.1.dtd">)

      nzb_after = fn prolog -> prolog <> doctype <> NzbFixture.document() end

      for {name, body, want} <- [
            {"an input tag left open", page <> "<input " <> fill, {:error, :challenge_page}},
            {"input tags left open", page <> :binary.copy("<input a ", 2_000_000),
             {:error, :challenge_page}},
            {"a comment left open", page <> "<!--" <> fill, {:error, :challenge_page}},
            {"closed input tags, then a password input",
             page <> :binary.copy("<INPUT >", 2_500_000) <> ~s(<input type="password">),
             {:error, :indexer_auth_failed}},
            {"type set to blank space", page <> ~s(<input type=) <> fill_space <> ">",
             {:error, :challenge_page}},
            {"a comment, then a password input",
             page <> "<!--" <> fill <> ~s(--><input type="password">),
             {:error, :indexer_auth_failed}},
            {"an XML declaration left open", "<?xml " <> fill, {:error, :bad_download_file}},
            {"a comment left open before the NZB", "<!--" <> fill, {:error, :bad_download_file}},
            {"a comment before the declaration", nzb_after.("<!--" <> fill <> "-->"), :nzb},
            {"blank space before the declaration", nzb_after.(:binary.copy(" ", 20_000_000)),
             :nzb}
          ] do
        want = if want == :nzb, do: {:ok, body}, else: want
        assert {name, check(body)} == {name, want}
      end
    end
  end

  # An NZB root with no end tag after its start tag is a file cut short (#1763).
  describe "an NZB cut short" do
    defp cut(body, bytes \\ 20), do: binary_part(body, 0, byte_size(body) - bytes)

    defp latin1_nzb,
      do:
        ~s(<?xml version="1.0" encoding="iso-8859-1" ?>\n) <>
          String.replace(NzbFixture.document(), "WEB-DL", "Caf\xe9")

    test "each cut form is :bad_download_file, from the source or another host" do
      for body <- [
            "<nzb><file>",
            cut(NzbFixture.minimal()),
            cut(latin1_nzb()),
            ~s(<n:nzb xmlns:n="x"><n:file/>),
            :zlib.gzip(cut(NzbFixture.minimal())),
            "<nzb/>",
            "<!-- </nzb> --><nzb><file>",
            "<nzb><file></nzb   ",
            "<nzb><file></nzbx></nzb-a>",
            "<nzb><file></nzb\v></nzb\f>",
            ~s(<n:nzb xmlns:n="x"><n:file/></nzb>)
          ],
          send <- [&from_source/2, &from_other_host/2] do
        send.(200, body)
        assert {body, fetch()} == {body, {:error, :bad_download_file}}
      end
    end
  end

  describe "rejected credentials" do
    test "a Newznab error 100 from the source origin in the ISO-8859-1 its declaration names is :indexer_auth_failed (#1754)" do
      body =
        ~s(<?xml version="1.0" encoding="ISO-8859-1"?><error code="100" description="Cl\xE9 invalide"/>)

      from_source(200, body)
      assert fetch() == {:error, :indexer_auth_failed}
    end

    test "the same error from another host is no file" do
      from_other_host(200, error_body(100, "Incorrect user credentials"))
      assert fetch() == {:error, :bad_download_file}
    end

    test "a cross-origin redirect that comes back to the source origin stays another host's" do
      serve(%{
        "/getnzb/1" => redirect_to("https://other.example/bounce"),
        "/bounce" => redirect_to("https://indexer.example/back"),
        "/back" => answer(200, error_body(100, "Incorrect user credentials"))
      })

      assert fetch() == {:error, :bad_download_file}
    end

    test "HTTP 401 from the source origin is :indexer_auth_failed, from another host a status" do
      from_source(401, "")
      assert fetch() == {:error, :indexer_auth_failed}

      from_other_host(401, "")
      assert fetch() == {:error, {:nzb_fetch_status, 401}}
    end

    # The status reads before the body, so a 404 or a 410 keeps its status. A body past the
    # answer parser's 4 MiB is sorted by its first 4 MiB, where blank space follows the element.
    test "a Newznab error 100 is :indexer_auth_failed on a 503 and past 4 MiB, on a 404 or a 410 it is not" do
      body = error_body(100, "Incorrect user credentials")
      oversize = padded(body)

      for {status, body, reason} <- [
            {503, body, :indexer_auth_failed},
            {404, body, {:nzb_fetch_status, 404}},
            {410, body, {:nzb_fetch_status, 410}},
            {503, oversize, :indexer_auth_failed},
            {200, oversize, :indexer_auth_failed}
          ] do
        from_source(status, body)
        result = fetch(@link, max_bytes: 5 * 1024 * 1024)
        assert {status, byte_size(body), result} == {status, byte_size(body), {:error, reason}}
      end
    end

    # #1855: the Cardigann grab passes `login_page_2xx: false` for an indexer with no
    # credentials. The option is true by default, which the rows without it show.
    test "under login_page_2xx: false a 2xx page with a password input is no login sign; a 401 or 403 page and a login redirect still are" do
      page = ~s(<!DOCTYPE html><html><form><input type="password" name="p"></form></html>)

      for {status, opts, reason} <- [
            {200, [login_page_2xx: false], :challenge_page},
            {203, [login_page_2xx: false], {:nzb_fetch_status, 203}},
            {401, [login_page_2xx: false], :indexer_auth_failed},
            {403, [login_page_2xx: false], :indexer_auth_failed},
            {200, [], :indexer_auth_failed},
            {203, [login_page_2xx: true], :indexer_auth_failed}
          ] do
        from_source(status, page)
        assert {status, opts, fetch(@link, opts)} == {status, opts, {:error, reason}}
      end

      serve(%{"/getnzb/1" => redirect_to("/login")})
      assert fetch(@link, login_page_2xx: false) == {:error, :indexer_auth_failed}
    end

    test "a password input inside an HTML comment, closed, left open or over several lines, is no login sign" do
      for comment <- [
            ~s(<!-- <input type="password"> -->),
            ~s(<!-- <input type="password">),
            ~s(<!--\n<input type="password">\n-->)
          ] do
        from_source(200, "<html><body>Try again#{comment}</body></html>")
        assert {comment, fetch()} == {comment, {:error, :challenge_page}}
      end
    end

    # #1769: the page is read as an HTML parser reads it, so these elements' text holds no
    # comment and no tag.
    test "a <!-- in the text of a script, style, textarea or title element hides no password input after it" do
      for element <- ["script", "style", "textarea", "title"] do
        page =
          ~s(<html><#{element}>var s = "<!--";</#{element}><input type="password"></html>)

        from_source(200, page)
        assert {page, fetch()} == {page, {:error, :indexer_auth_failed}}
      end
    end

    test "a password input written as the text of a script, style, textarea or title element is no login sign" do
      for element <- ["script", "style", "textarea", "title"] do
        page = ~s(<html><#{element}><input type="password"></#{element}></html>)
        from_source(200, page)
        assert {page, fetch()} == {page, {:error, :challenge_page}}
      end
    end

    test "<!--> and <!---> close their comment at once, so a password input after them is a login sign" do
      for opener <- ["<!-->", "<!--->"] do
        page = ~s(<html>#{opener}<input type="password"><!-- c --></html>)
        from_source(200, page)
        assert {page, fetch()} == {page, {:error, :indexer_auth_failed}}
      end
    end

    test "a type written with a character reference, or in upper case, still reads password" do
      for page <- [
            ~s(<html><input type="&#112;assword"></html>),
            ~s(<html><INPUT TYPE=PASSWORD></html>)
          ] do
        from_source(200, page)
        assert {page, fetch()} == {page, {:error, :indexer_auth_failed}}
      end
    end

    test "a password input after a closed comment is a login sign; an input tag ends at a comment's >" do
      for {page, reason} <- [
            {~s(<html><!-- note --><input type="password"></html>), :indexer_auth_failed},
            {~s(<html><input <!-- x --> type="password"></html>), :challenge_page}
          ] do
        from_source(200, page)
        assert {page, fetch()} == {page, {:error, reason}}
      end
    end

    test "a password input is read in any case, after other tags and inputs, to its tag's end" do
      for {page, reason} <- [
            {~s(<html><INPUT name="u"><Input\nTYPE = 'Password'></html>), :indexer_auth_failed},
            {~s(<html><input name="u"><input value=">" type="password"></html>),
             :indexer_auth_failed},
            {~s(<html><inputs type="password"></html>), :challenge_page},
            {~s(<html><input type="passwords"></html>), :challenge_page},
            {~s(<html><p type="password"><input name="u"></html>), :challenge_page},
            {~s(<html><input name="u"> type="password"</html>), :challenge_page},
            {~s(<html><input name="u" type="password"), :challenge_page}
          ] do
        from_source(200, page)
        assert {page, fetch()} == {page, {:error, reason}}
      end
    end

    # `Fetch` stops at a redirect to a login path; any other answer from such a path is read as
    # its status and body say.
    test "a 304 from a /login link is its status, not a login redirect" do
      serve(%{"/login" => answer(304, "")})
      assert fetch("https://indexer.example/login") == {:error, {:nzb_fetch_status, 304}}
    end

    test "an attribute that only ends in type is no password input" do
      from_source(200, ~s(<html><input data-type="password" name="q"></html>))
      assert fetch() == {:error, :challenge_page}
    end

    test "a body that is no HTML page is no login sign, password input or not" do
      from_source(200, ~s(user notes: <input type="password">))
      assert fetch() == {:error, :bad_download_file}
    end

    # `Fetch` sets the content type aside while Req reads the answer; a header the server sends
    # under the name Fetch might use is not a content type.
    test "a header the server names x-cinder-content-type is no content type" do
      from_source(200, ~s(<form><input type="password"></form>), [
        {"x-cinder-content-type", "text/html"}
      ])

      assert fetch() == {:error, :bad_download_file}
    end

    test "a login page on another host, or the page a /login redirect there reaches, is a challenge page" do
      from_other_host(200, ~s(<html><input type="password"></html>))
      assert fetch() == {:error, :challenge_page}

      serve(%{
        "/getnzb/1" => redirect_to("https://other.example/login"),
        "/login" => answer(200, "<html>Sign in</html>")
      })

      assert fetch() == {:error, :challenge_page}
    end
  end

  describe "a limit" do
    test "a limit from another host keeps its status, so it is no limit of the indexer's" do
      from_other_host(429, "", [{"retry-after", "120"}])
      assert fetch() == {:error, {:nzb_fetch_status, 429}}

      from_other_host(200, error_body(500, "Request limit reached"))
      assert fetch() == {:error, {:nzb_fetch_status, 200}}
    end
  end

  describe "a capped failure" do
    test "Newznab error 900, and 500 or 501 without \"limit\", are indexer errors" do
      for code <- [900, 500, 501] do
        from_source(200, error_body(code, "Internal error"))
        assert {code, fetch()} == {code, {:error, {:indexer_error, code}}}

        from_other_host(200, error_body(code, "Internal error"))
        assert {code, fetch()} == {code, {:error, {:nzb_fetch_status, 200}}}
      end
    end

    test "an HTML page with no password input from the source origin is a challenge page" do
      from_source(200, "  <!doctype html><html><body>Checking your browser</body></html>")
      assert fetch() == {:error, :challenge_page}

      from_source(200, "<p>Just a moment</p>", [{"content-type", "text/html; charset=utf-8"}])
      assert fetch() == {:error, :challenge_page}
    end
  end

  # The answer parser reads at most 4 MiB, so the check hands it a longer body's first 4 MiB
  # (#1767). After blank space, what follows the cut never reaches the parser.
  describe "a body past the answer parser's 4 MiB" do
    @big 5 * 1024 * 1024

    test "an RSS document is :bad_download_file and an HTML page :challenge_page" do
      from_source(200, padded("<rss><channel></channel></rss>"))
      assert fetch(@link, max_bytes: @big) == {:error, :bad_download_file}

      from_source(200, padded("<!doctype html><html><body>Checking your browser</body></html>"))
      assert fetch(@link, max_bytes: @big) == {:error, :challenge_page}
    end

    test "the answer parser never reads what follows blank space to the cut" do
      error = error_body(100, "Incorrect user credentials")

      for tail <- ["<rss>junk", "<!DOCTYPE error>", "<error code=\"300\"/>"] do
        from_source(200, padded(error) <> tail)
        assert {tail, fetch(@link, max_bytes: @big)} == {tail, {:error, :indexer_auth_failed}}
      end
    end
  end
end
