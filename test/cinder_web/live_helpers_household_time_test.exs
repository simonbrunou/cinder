# `format_household_time/2` reads the household zone from the `:cinder` env, which
# `Cinder.ConfigCase.put_env/2` sets process-globally, so this module is not async.
defmodule CinderWeb.LiveHelpersHouseholdTimeTest do
  use ExUnit.Case, async: false

  import CinderWeb.LiveHelpers, only: [format_household_time: 2]

  alias Cinder.ConfigCase

  # Asia/Tokyo is UTC+9 all year (no DST), so each expected string below is a fixed literal.
  setup do
    ConfigCase.put_env(:household_timezone, "Asia/Tokyo")
    Gettext.put_locale(CinderWeb.Gettext, "en")
    :ok
  end

  test "a time on the household's today shows hours and minutes alone" do
    now = ~U[2026-06-03 01:00:00Z]

    assert format_household_time(~U[2026-06-03 05:35:00Z], now) == "14:35"
  end

  test "a time on another household day shows the date, then the time" do
    now = ~U[2026-06-03 01:00:00Z]

    assert format_household_time(~U[2026-06-05 05:35:00Z], now) == "Jun 5, 14:35"
    assert format_household_time(~U[2026-06-01 05:35:00Z], now) == "Jun 1, 14:35"
  end
end
