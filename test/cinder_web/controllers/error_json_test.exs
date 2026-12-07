defmodule CinderWeb.ErrorJSONTest do
  use CinderWeb.ConnCase, async: true

  test "renders 404" do
    assert CinderWeb.ErrorJSON.render("404.json", %{}) == %{errors: %{detail: "Not Found"}}
  end
end
