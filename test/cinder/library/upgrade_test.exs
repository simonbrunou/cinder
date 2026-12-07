defmodule Cinder.Library.UpgradeTest do
  use ExUnit.Case, async: true
  alias Cinder.Library.Upgrade

  @pref ["2160p", "1080p", "720p"]
  defp q(res, size, lang, source \\ nil),
    do: %{resolution: res, size: size, language: lang, source: source}

  test "nil baseline is always an upgrade" do
    assert Upgrade.better?(q("720p", 1, "en"), q(nil, nil, nil), nil, @pref)
  end

  test "better resolution wins; nil resolution never out-ranks a known one" do
    assert Upgrade.better?(q("1080p", 1, "en"), q("720p", 9_000, "en"), nil, @pref)
    refute Upgrade.better?(q(nil, 9_000, "en"), q("1080p", 1, "en"), nil, @pref)
  end
end
