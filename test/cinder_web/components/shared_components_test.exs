defmodule CinderWeb.SharedComponentsTest do
  use ExUnit.Case, async: true

  alias CinderWeb.SettingsComponents

  test "settings validation copy is translated without exposing internal keys" do
    Gettext.put_locale(CinderWeb.Gettext, "fr")
    on_exit(fn -> Gettext.put_locale(CinderWeb.Gettext, "en") end)

    message = SettingsComponents.invalid_band_message(["movies_min_size"])
    assert message =~ "Taille minimale (Go)"
    refute message =~ "movies_min_size"
  end
end
