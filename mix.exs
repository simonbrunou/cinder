defmodule Cinder.MixProject do
  use Mix.Project

  @version "3.0.1"
  @source_url "https://github.com/simonbrunou/cinder"
  @description "Self-hosted Sonarr/Radarr/Seerr and Readarr/Bookshelf replacement for movies, TV, e-books, and audiobooks, on Phoenix/LiveView."

  def project do
    [
      app: :cinder,
      version: @version,
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      description: @description,
      source_url: @source_url,
      package: package(),
      hex: hex(),
      # `#:` references name the file only: a line number goes stale whenever an edit moves a
      # gettext call, and `gettext.extract --check-up-to-date` then fails on a catalog whose
      # messages did not change.
      gettext: [write_reference_line_numbers: false]
    ]
  end

  # The standalone tasks the docs name run in the env a seeded worktree holds
  # (docs/agents/workflow.md "Worktrees").
  def cli do
    [
      preferred_envs: [
        format: :test,
        credo: :test,
        "gettext.extract": :test,
        "test.unchecked": :test
      ]
    ]
  end

  # Two LOW advisories that `mix hex.audit` (a required CI check) fails on, both terminal
  # escape-sequence injection in an *interactive* mix task run by a developer — `mix
  # igniter.install`'s confirmation prompt and `mix usage_rules.search_docs` — via package
  # metadata fetched from Hex. Neither is reachable from the release: `usage_rules` is
  # `only: [:dev]` and `igniter` is nothing but its transitive dependency, so neither ships in
  # the container nor runs on a request. They are acknowledged rather than fixed because the
  # fixed versions are not free: `usage_rules` 1.2.8 replaces the `mix usage_rules.sync AGENTS.md
  # --all --link-to-folder deps --remove-missing` CLI that AGENTS.md documents with an in-mix.exs
  # config block, and `igniter` 0.8.4 resolves `req` — the HTTP client behind every external
  # service — from 0.6.2 up to 0.7.4, whose breaking changes (the `run_finch`/`run_plug` steps
  # becoming adapter modules) deserve their own change, not a drive-by inside an audit fix.
  #
  # CVE-2026-95105 (Cloak, HIGH): `Cloak.Ciphers.AES.CTR` stores ciphertext with no MAC, so
  # anyone who can write the encrypted store can bit-flip a known plaintext. Cinder never
  # configures that cipher: `Cinder.Vault`'s only cipher is `Cloak.Ciphers.AES.GCM`
  # (config/runtime.exs), which authenticates the ciphertext and makes a tampered secret decode
  # to `:error` (`Cinder.Settings.Crypto.decrypt_secret/1`). No fixed Cloak release exists;
  # if one ships, take it and drop this entry. Do not add a CTR cipher to the vault.
  defp hex do
    [
      ignore_advisories: [
        "CVE-2026-82710",
        "CVE-2026-82584",
        "CVE-2026-95105"
      ]
    ]
  end

  # Package metadata. Not published to Hex; present for discoverability + SPDX licensing.
  defp package do
    [
      licenses: ["GPL-3.0-or-later"],
      links: %{"GitHub" => @source_url}
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Cinder.Application, []},
      extra_applications: [:logger, :runtime_tools, :xmerl]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:bcrypt_elixir, "~> 3.0"},
      {:wax_, "~> 0.7.0"},
      {:assent, "~> 0.3.1"},
      {:tidewave, "~> 0.6", only: [:dev]},
      {:usage_rules, "~> 0.1", only: [:dev]},
      {:phoenix, "~> 1.8.7"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.13"},
      {:ecto_sqlite3, ">= 0.0.0"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.2"},
      # Cinder.Indexers.ParserWorker parses indexer pages with it in a separate OS process, the
      # only caller under lib/ (test/code_health/lazy_html_caller_test.exs), and
      # Phoenix.LiveViewTest queries rendered views with it.
      {:lazy_html, ">= 0.1.0"},
      {:phoenix_live_dashboard, "~> 0.8.3"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "~> 1.16"},
      {:gen_smtp, "~> 1.2"},
      {:req, "~> 0.5"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:tz, "~> 0.28"},
      {:bandit, "~> 1.5"},
      {:cloak, "~> 1.1"},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      # Cinder.Indexers.Definitions.Loader reads Cardigann definitions at runtime with the yamerl
      # it brings in, and the code_health fences read the workflows with it.
      {:yaml_elixir, "~> 2.11"},
      # The Newznab and Torznab adapters parse their caps answers with it
      # (`Cinder.Acquisition.Indexer.Newznab.XML`), which refuses a document type declaration.
      {:saxy, "~> 1.7"},
      # The oracle of the tests of `Cinder.Acquisition.Indexer.Cardigann.XmlTree`, the selector
      # matcher on an XML search answer, which replaced Floki's engine (#1870).
      {:floki, "~> 0.38", only: :test},
      {:mox, "~> 1.3", only: :test}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: [
        "compile --warnings-as-errors",
        "format --check-formatted",
        "credo --strict",
        "ecto.create --quiet",
        "ecto.migrate --quiet",
        # Fails the run on a compiler warning from a test file too (#855).
        &run_suite(["--warnings-as-errors" | &1])
      ],
      # For red runs and mutation checks (docs/agents/testing.md): `test` without its compile,
      # format and Credo gates. It calls the ExUnit task itself, since a "test" entry here
      # resolves to the gated alias above.
      "test.unchecked": ["ecto.create --quiet", "ecto.migrate --quiet", &run_test_paths/1],
      "assets.setup": ["tailwind.install --if-missing", "esbuild.install --if-missing"],
      "assets.build": ["compile", "tailwind cinder", "esbuild cinder"],
      "assets.deploy": [
        "tailwind cinder --minify",
        "esbuild cinder --minify",
        "phx.digest"
      ]
    ]
  end

  # A bare `mix test` runs the suite in CINDER_TEST_PARTITIONS partitions (default 4), each a
  # `mix test.unchecked` child with its own database file and build folder; a path argument, `1`,
  # or a switch that cannot work across partitions runs one process here (#1473). The module is
  # test/support code, which the alias's compile step has just built.
  defp run_suite(args) do
    Cinder.TestPartitions.run(args, System.get_env("CINDER_TEST_PARTITIONS"), &run_test_paths/1)
  end

  # Both test aliases end here. Mix's test task fails on given paths only when none of them
  # matches a file or directory, so a mistyped test file among real ones runs nothing for it
  # and the run still exits 0 (#786).
  defp run_test_paths(args) do
    case missing_test_paths(args) do
      [] -> Mix.Tasks.Test.run(args)
      missing -> Mix.raise("mix test: no such test path: " <> Enum.join(missing, ", "))
    end
  end

  @doc false
  # Each argument naming a path under test/ (relative, `./`-prefixed or absolute, with or
  # without `:line` suffixes) that no file or directory matches. A path outside test/ is not
  # checked, and neither is a switch or its value, since none of them names a path under test/.
  def missing_test_paths(args) do
    for arg <- args,
        path = String.replace(arg, ~r/(:\d+)+$/, ""),
        String.starts_with?(Path.relative_to_cwd(path), "test/"),
        not File.exists?(path),
        do: arg
  end
end
