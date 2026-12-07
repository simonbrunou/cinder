defmodule Cinder.Settings.DefinitionTest do
  use ExUnit.Case, async: true

  alias Cinder.LibraryKind
  alias Cinder.Settings
  alias Cinder.Settings.Definition

  test "one!/1 finds the single definition a filter names, and raises unless exactly one matches" do
    assert %Definition{key: "smtp_ssl"} =
             Settings.Registry.one!(target: {:writer, :mailer}, slot: :ssl)

    assert %Definition{key: "smtp_host"} =
             Settings.Registry.one!(target: {:module, Cinder.Mailer, :relay})

    assert_raise ArgumentError, ~r/no setting definition/, fn ->
      Settings.Registry.one!(target: {:writer, :no_such_writer})
    end

    assert_raise ArgumentError, ~r/2 setting definitions/, fn ->
      Settings.Registry.one!(target: {:writer, :download_clients}, save: :read_only)
    end
  end

  # The release-rule slots each video kind has, written out independently of the registry.
  @release_slots [
    :min_size,
    :max_size,
    :preferred_resolutions,
    :preferred_sources,
    :preferred_terms,
    :blocked_terms,
    :upgrade_cutoff
  ]

  test "release_env_key!/2 returns each release rule's own env target, for every video kind" do
    pairs = for kind <- LibraryKind.video(), slot <- @release_slots, do: {kind, slot}
    assert length(pairs) == length(Settings.Registry.definitions(group: :releases))

    for {kind, slot} <- pairs do
      assert %Definition{target: {:env, env_key}} =
               Settings.Registry.one!(group: :releases, kind: kind, slot: slot)

      assert Settings.Registry.release_env_key!(kind, slot) == env_key
    end
  end

  # A library root and a Plex section are per-kind definitions too, but no release rule.
  test "release_env_key!/2 refuses a kind and slot no release-rule definition names" do
    for {kind, slot} <- [
          {:movies, :no_such_slot},
          {:ebook, :min_size},
          {:audiobook, :preferred_terms},
          {:movies, :library_path},
          {:tv, :plex_section}
        ] do
      assert_raise ArgumentError, ~r/no release-rule setting definition/, fn ->
        Settings.Registry.release_env_key!(kind, slot)
      end
    end
  end
end
