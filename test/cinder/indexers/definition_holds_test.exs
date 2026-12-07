defmodule Cinder.Indexers.DefinitionHoldsTest do
  # Each Cardigann configured indexer's running and held copies through `apply_set/2` and
  # `accept/3` (#1668; #1616 rules 5, 6, 8 and 13, #1620 points 3, 10 and
  # 12). Every definition is written for Cinder (`Cinder.DefinitionFixtures`), and the load
  # verdicts come from its `check/1`.
  #
  # Not async: the apply's own check tasks reach the test's sandbox connection only in shared
  # mode.
  use Cinder.DataCase, async: false

  import Cinder.DefinitionFixtures

  alias Cinder.Indexers
  alias Cinder.Indexers.Definitions
  alias Cinder.Indexers.Definitions.{Copy, Pin}

  @base definition()

  # The four indexer states of the hold table, each a configured indexer on `@base`: no
  # credentials (every secret at its default), a secret typed equal to its public default, a
  # secret that differs from its default, and secrets that do not decrypt.
  defp four_indexers do
    secret = cardigann!(@base, %{"password" => "hunter2"})
    locked = cardigann!(@base, %{"password" => "hunter2"})
    :ok = undecryptable!(locked)

    %{
      public: cardigann!(@base),
      default_secret: cardigann!(@base, %{"apikey" => "public-key"}),
      secret: secret,
      undecryptable: locked
    }
  end

  defp settings_without(name), do: Enum.reject(settings(), &(&1["name"] == name))

  defp retyped(name, type),
    do: Enum.map(settings(), &if(&1["name"] == name, do: %{&1 | "type" => type}, else: &1))

  @newer definition("tracker", %{"name" => "For a newer Cinder"})

  # Each candidate of the hold table: the answer files that carry it, the candidate copy, and
  # what it makes each indexer state do. `:apply` and `:keep` name the running copy; any other
  # value is the hold's reason, with the candidate held unless it needs a newer Cinder.
  defp candidates do
    [
      loads: {definition("tracker", %{"name" => "Renamed"}), [], :apply, :apply},
      fails: {failing("candidate"), [], :fails, :fails},
      not_supported:
        {definition("tracker-ns"), [], {:not_supported, :html_search},
         {:not_supported, :html_search}},
      needs_newer_cinder:
        {@base, [{"v13", "tracker.yml", @newer}], {:needs_newer_cinder, 13},
         {:needs_newer_cinder, 13}},
      new_host:
        {definition("tracker", %{"description" => "Mirror at https://new.invalid/"}), [], :apply,
         :hosts},
      unknown_host:
        {definition("tracker", %{
           "description" => "At https://{{ if .Config.freeleech }}fl{{ end }}.invalid/"
         }), [], :apply, :hosts},
      certificates:
        {definition("tracker", %{"certificates" => ["AB:CD"]}), [], :apply, :certificates},
      removed_credential:
        {definition("tracker", %{"settings" => settings_without("password")}), [], :apply,
         :removed_credential},
      retyped_credential:
        {definition("tracker", %{"settings" => retyped("password", "text")}), [], :apply,
         :retyped_credential}
    ]
  end

  defp expected_pin(:apply, candidate), do: %{running: blob_sha(candidate), held: nil, hold: nil}

  defp expected_pin({:needs_newer_cinder, _version} = newer, _candidate),
    do: %{running: blob_sha(@base), held: nil, hold: newer}

  defp expected_pin(reason, candidate),
    do: %{running: blob_sha(@base), held: blob_sha(candidate), hold: reason}

  describe "the hold table" do
    for {name, _cell} <- [
          loads: nil,
          fails: nil,
          not_supported: nil,
          needs_newer_cinder: nil,
          new_host: nil,
          unknown_host: nil,
          certificates: nil,
          removed_credential: nil,
          retyped_credential: nil
        ] do
      test "candidate #{name} by every indexer state" do
        {candidate, more, public, secret} = Keyword.fetch!(candidates(), unquote(name))
        mirror!(@base)
        indexers = four_indexers()
        mirror!(candidate, more)

        # Every update of an indexer whose secrets do not decrypt is held under its own reason;
        # a copy only a newer Cinder reads is no update this one can run.
        undecryptable =
          if match?({:needs_newer_cinder, _}, public), do: public, else: :undecryptable

        expected = [
          public: expected_pin(public, candidate),
          default_secret: expected_pin(public, candidate),
          secret: expected_pin(secret, candidate),
          undecryptable: expected_pin(undecryptable, candidate)
        ]

        assert for({state, _} <- expected, do: {state, pin(indexers[state])}) == expected
      end
    end
  end

  describe "later answers" do
    test "an indexer with another credential holds a copy that brings back a left secret" do
      mirror!(@base)
      indexer = cardigann!(@base, %{"username" => "alice", "password" => "hunter2"})
      without = definition("tracker", %{"settings" => settings_without("password")})
      mirror!(without)
      :ok = Definitions.accept(indexer.id, blob_sha(without), nil)

      back = definition("tracker", %{"name" => "Back"})
      mirror!(back)

      assert pin(indexer) ==
               %{running: blob_sha(without), held: blob_sha(back), hold: :retyped_credential}
    end

    test "a running copy that no longer parses holds a loading copy on hosts for a secret" do
      mirror!(@base)
      secret = cardigann!(@base, %{"password" => "hunter2"})
      running = Repo.get!(Pin, secret.id).running_copy_id
      Repo.update_all(from(c in Copy, where: c.id == ^running), set: [bytes: failing("now")])

      renamed = definition("tracker", %{"name" => "Renamed"})
      mirror!(renamed)

      assert pin(secret) == %{running: blob_sha(@base), held: blob_sha(renamed), hold: :hosts}
    end

    test "a name only a folder above the engine holds keeps the running copy, needing a newer Cinder" do
      mirror!(@base)
      indexer = cardigann!(@base, %{"password" => "hunter2"})

      assert {:ok, _state} = apply_files([{"v13", "tracker.yml", @newer}])

      assert pin(indexer) ==
               %{running: blob_sha(@base), held: nil, hold: {:needs_newer_cinder, 13}}

      assert Definitions.indexer_codes() == %{indexer.id => {:held, {:needs_newer_cinder, 13}}}
    end

    @tag :capture_log
    test "a copy with no load result under the current fingerprint changes nothing" do
      mirror!(@base)
      indexer = cardigann!(@base, %{"password" => "hunter2"})
      mirror!(failing("held"))
      before = pin(indexer)

      # A check that times out stores no result for the new copy.
      unchecked = definition("tracker", %{"name" => "Unchecked"})

      assert {:ok, _state} =
               apply_files([{"v11", "tracker.yml", unchecked}],
                 check: fn _bytes -> Process.sleep(:infinity) end,
                 timeout_ms: 50
               )

      assert pin(indexer) == before
    end
  end

  describe "accept/3" do
    setup do
      mirror!(@base)
      indexer = cardigann!(@base, %{"password" => "hunter2"})
      hosted = definition("tracker", %{"description" => "https://new.invalid/"})
      mirror!(hosted)
      %{indexer: indexer, hosted: hosted}
    end

    test "refuses a gone id", ctx do
      :ok = Indexers.delete(nil, ctx.indexer.id, ctx.indexer.lock_version)
      assert {:error, :not_found} = Definitions.accept(ctx.indexer.id, blob_sha(ctx.hosted), nil)
    end

    test "refuses an undecryptable indexer", ctx do
      :ok = undecryptable!(ctx.indexer)

      assert {:error, :undecryptable} =
               Definitions.accept(ctx.indexer.id, blob_sha(ctx.hosted), nil)

      assert pin(ctx.indexer).held == blob_sha(ctx.hosted)
    end
  end

  describe "held_hosts/1 for a copy that declares a left secret again" do
    # The running copy moved to a new host while it declared no password, so that host is
    # already the running copy's: Accept's confirm still names every host the secret would reach.
    test "lists every host of the held copy" do
      mirror!(@base)
      indexer = cardigann!(@base, %{"password" => "hunter2"})
      without = definition("tracker", %{"settings" => settings_without("password")})
      mirror!(without)
      :ok = Definitions.accept(indexer.id, blob_sha(without), nil)

      hosted = %{"description" => "https://new.invalid/"}
      mirror!(definition("tracker", Map.put(hosted, "settings", settings_without("password"))))
      back = definition("tracker", hosted)
      mirror!(back)
      assert pin(indexer).hold == :retyped_credential

      assert Definitions.held_hosts(indexer.id) ==
               {:ok, ["new.invalid", "tracker.invalid", "wiki.invalid"]}
    end
  end
end
