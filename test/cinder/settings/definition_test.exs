defmodule Cinder.Settings.DefinitionTest do
  use ExUnit.Case, async: true

  alias Cinder.LibraryKind
  alias Cinder.Settings
  alias Cinder.Settings.Definition

  # `Cinder.Settings` encrypts a value on save only while `Registry.definition/1` answers a secret
  # definition for its key, and `form_state/0` returns to the settings page the value of each
  # `:text` definition the settings form shows. So once a secret definition's shape becomes
  # `:text`, the default, the next save of the key stores it unencrypted, and the page reads the
  # stored value of a key the form shows. The list is written out by hand, as a truth apart from
  # the registry, and a new `:secret` definition adds its key to it. No key has two definitions,
  # and `Registry.definition/1` answers that one: the store reads the lookup, and `form_state/0`
  # reads each definition the form shows.
  test "the registry defines each setting key once and marks exactly the listed keys as secret" do
    definitions = Settings.definitions()
    keys = Enum.map(definitions, & &1.key)

    assert keys -- Enum.uniq(keys) == []
    assert for(d <- definitions, Settings.Registry.definition(d.key) != d, do: d.key) == []

    secret = for definition <- definitions, Definition.secret?(definition), do: definition.key

    assert Enum.sort(secret) ==
             Enum.sort(~w(
               audiobookshelf_api_key discord_webhook_url hardcover_api_key jellyfin_api_key
               libretranslate_api_key nzbget_password oidc_client_secret opensubtitles_api_key
               opensubtitles_password opensubtitles_username plex_token prowlarr_api_key
               qbittorrent_password sabnzbd_api_key smtp_password tmdb_token
               transmission_password webhook_auth_header radarr_api_key sonarr_api_key
               readarr_api_key
             ))
  end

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
