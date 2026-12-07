defmodule CinderWeb.SignInRefusalTest do
  use ExUnit.Case, async: true

  alias CinderWeb.SignInRefusal

  describe "render/1" do
    test "a changeset becomes the sorted names of its fields with errors, never their values" do
      changeset =
        {%{}, %{email: :string, plex_id: :integer}}
        |> Ecto.Changeset.cast(%{email: "secret@example.com", plex_id: "x"}, [:email, :plex_id])
        |> Ecto.Changeset.add_error(:email, "has already been taken")

      assert SignInRefusal.render(changeset) == "changeset:email,plex_id"
    end

    test "an exception becomes its module name and never its message" do
      exception = RuntimeError.exception("secret-token-123")
      assert SignInRefusal.render(exception) == "RuntimeError"

      response = %Assent.HTTPAdapter.HTTPResponse{status: 400, body: "secret-token-123"}
      exception = %Assent.InvalidResponseError{response: response}
      assert SignInRefusal.render(exception) == "Assent.InvalidResponseError"
    end

    test "a map and a list become placeholders, whatever they hold" do
      assert SignInRefusal.render(%{token: "secret-token-123"}) == "map"
      assert SignInRefusal.render([%{"accessToken" => "secret-token-123"}]) == "list"
      assert SignInRefusal.render([1 | 2]) == "list"
    end

    test "atoms and numbers print as they are, quoted when they hold a space, \" or =" do
      assert SignInRefusal.render(:forbidden) == "forbidden"
      assert SignInRefusal.render(nil) == "nil"
      assert SignInRefusal.render(42) == "42"
      assert SignInRefusal.render(:"a b") == ~s("a b")
      assert SignInRefusal.render(:"a\"b") == ~s("a\\"b")
      assert SignInRefusal.render(:"a=b") == ~s("a=b")
      assert SignInRefusal.render(:"") == ~s("")
    end

    test "any other term prints as term, a bitstring holding an email included" do
      for other <- [self(), make_ref(), fn -> :ok end, <<"me@example.com", 1::3>>] do
        assert SignInRefusal.render(other) == "term", inspect(other)
      end

      assert SignInRefusal.render({:error, <<"me@example.com", 1::3>>}) == "{error,term}"
    end
  end

  describe "at/2" do
    test "passes {:ok, value} through and tags anything else with the step" do
      assert SignInRefusal.at(:account, {:ok, 1}) == {:ok, 1}
      assert SignInRefusal.at(:account, {:error, :nope}) == {:refused, :account, :nope, []}
      assert SignInRefusal.at(:account, :ok) == {:refused, :account, :ok, []}
      assert SignInRefusal.at(:account, :error) == {:refused, :account, :error, []}
    end
  end
end
