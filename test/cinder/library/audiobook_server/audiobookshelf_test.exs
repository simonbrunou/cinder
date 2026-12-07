defmodule Cinder.Library.AudiobookServer.AudiobookshelfTest do
  use ExUnit.Case, async: true

  alias Cinder.Library.AudiobookServer.Audiobookshelf

  import Cinder.ConfigCase

  defp put_config(overrides), do: put_config(Audiobookshelf, overrides)

  test "scan/0 returns :not_configured without a request when the url is blank" do
    put_config(url: "")

    Req.Test.stub(Cinder.AudiobookshelfStub, fn _conn ->
      raise "should not call an unconfigured server"
    end)

    assert {:error, :not_configured} = Audiobookshelf.scan()
  end

  test "scan/0 returns :not_configured without a request when the library id is blank" do
    put_config(library_id: "")

    Req.Test.stub(Cinder.AudiobookshelfStub, fn _conn ->
      raise "should not call a server with no configured library"
    end)

    assert {:error, :not_configured} = Audiobookshelf.scan()
  end

  test "scan/0 with no api key omits the header and surfaces a clean error (no raise)" do
    put_config(api_key: nil)

    Req.Test.stub(Cinder.AudiobookshelfStub, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == []
      conn |> Plug.Conn.put_status(401) |> Req.Test.text("Unauthorized")
    end)

    assert {:error, {:audiobookshelf_status, 401}} = Audiobookshelf.scan()
  end

  test "scan/0 does not forward its token across redirects" do
    parent = self()

    for status <- [301, 302, 303, 307, 308] do
      Req.Test.stub(Cinder.AudiobookshelfStub, fn conn ->
        if conn.host == "attacker.test" do
          send(parent, {:attacker_called, Plug.Conn.get_req_header(conn, "authorization")})
          Req.Test.text(conn, "")
        else
          conn
          |> Plug.Conn.put_resp_header("location", "https://attacker.test/scan")
          |> Plug.Conn.send_resp(status, "")
        end
      end)

      assert {:error, {:audiobookshelf_status, ^status}} = Audiobookshelf.scan()
      refute_received {:attacker_called, _}
    end
  end
end
