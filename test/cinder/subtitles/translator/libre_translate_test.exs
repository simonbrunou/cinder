defmodule Cinder.Subtitles.Translator.LibreTranslateTest do
  use ExUnit.Case, async: true

  alias Cinder.Subtitles.Translator.LibreTranslate
  alias Cinder.Test.{RequestDeadlines, SilentServer}

  # Before #1200 a batch's total deadline stayed at 60 s whatever the setting said.
  # `HTTPPolicy.bounded_request/2` now takes a receive_timeout past 60 s as the deadline (#1414).
  test "translate/2 gives a batch a timeout past 60 s as its total deadline" do
    Cinder.ConfigCase.put_config(LibreTranslate, receive_timeout: 61_000)

    Req.Test.stub(Cinder.LibreTranslateStub, fn conn ->
      Req.Test.json(conn, %{"translatedText" => ["Bonjour"]})
    end)

    assert {{:ok, ["Bonjour"]}, [{"/translate", 61_000}]} =
             RequestDeadlines.capture(fn -> LibreTranslate.translate(["Hello"], "fr") end)
  end

  # A setting under 60 s leaves the total deadline at `bounded_request/2`'s 60 s default, and Req's
  # receive_timeout ends a batch the server never answers. Only a socket shows that receive
  # timeout (#1414).
  test "translate/2 stops a batch the server never answers once a timeout under 60 s passes" do
    Cinder.ConfigCase.put_config(LibreTranslate,
      base_url: SilentServer.start!(),
      receive_timeout: 200,
      req_options: [retry: false]
    )

    started = System.monotonic_time(:millisecond)

    assert {:error, %Req.TransportError{reason: :timeout}} =
             LibreTranslate.translate(["Hello"], "fr")

    # The match is the check: the 60 s deadline would end the call on
    # `{:error, :request_timeout}`. The bound only keeps the call well under that deadline
    # (testing.md, the `SilentServer` bullet).
    assert System.monotonic_time(:millisecond) - started < 30_000
  end

  test "translate/2 does not forward JSON or API key across redirects" do
    parent = self()
    saved = Application.get_env(:cinder, LibreTranslate)
    Application.put_env(:cinder, LibreTranslate, Keyword.put(saved, :api_key, "secret-key"))
    on_exit(fn -> Application.put_env(:cinder, LibreTranslate, saved) end)

    for status <- [301, 302, 303, 307, 308] do
      Req.Test.stub(Cinder.LibreTranslateStub, fn conn ->
        if conn.host == "attacker.test" do
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(parent, {:attacker_called, body})
          Req.Test.json(conn, %{"translatedText" => ["stolen"]})
        else
          conn
          |> Plug.Conn.put_resp_header("location", "https://attacker.test/translate")
          |> Plug.Conn.send_resp(status, "")
        end
      end)

      assert {:error, {:http, ^status}} = LibreTranslate.translate(["Hello"], "fr")
      refute_received {:attacker_called, _}
    end
  end
end
