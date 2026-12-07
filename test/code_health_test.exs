defmodule Cinder.CodeHealthTest do
  @moduledoc """
  Guards against a single `lib/` file regrowing into an unreviewable mega-module (the trigger for
  the 2026-07-26 `Cinder.Catalog` split), and holds the repo-wide fences earlier issues drew. Most
  fences have a comment that names the issue behind them. A new fence goes in its own file under
  `test/code_health/`.
  """
  use Cinder.CodeHealthCase, async: true

  @max_lines 1500

  test "no lib/ file exceeds #{@max_lines} lines" do
    offenders =
      "lib/**/*.ex"
      |> Path.wildcard()
      |> Enum.map(fn path -> {path, path |> File.read!() |> String.split("\n") |> length()} end)
      |> Enum.filter(fn {_path, lines} -> lines > @max_lines end)

    assert offenders == [],
           "the following file(s) exceed #{@max_lines} lines — split it by concept, the " <>
             "way #740 split Cinder.Catalog:\n" <>
             Enum.map_join(offenders, "\n", fn {path, lines} -> "  #{path} (#{lines} lines)" end)
  end

  # #739: the staging engine settles nothing about media. Calls back into `Cinder.Library` are how
  # keep-or-replace and quality decisions used to creep into it, and why books needed an entry
  # point of their own.
  test "the staging engine calls nothing in Cinder.Library itself" do
    {:ok, ast} = "lib/cinder/library/stage_engine.ex" |> File.read!() |> Code.string_to_quoted()

    {_ast, calls} =
      Macro.prewalk(ast, [], fn
        # `alias Cinder.Library.{A, B}` parses as a call to `:{}`; it names submodules only.
        {{:., _, [{:__aliases__, _, aliases}, fun]}, meta, _args} = node, acc
        when aliases in [[:Library], [:Cinder, :Library]] and fun != :{} ->
          {node, ["Library.#{fun} (line #{meta[:line]})" | acc]}

        node, acc ->
          {node, acc}
      end)

    assert calls == [],
           "StageEngine must not call `Cinder.Library`; settle the decision in the stager and " <>
             "pass it in:\n  " <> Enum.join(calls, "\n  ")
  end

  # #740: the facade holds no implementation, so nothing a concept needs can land there.
  test "Cinder.Catalog only delegates" do
    {:ok, ast} = "lib/cinder/catalog.ex" |> File.read!() |> Code.string_to_quoted()

    {_ast, defs} =
      Macro.prewalk(ast, [], fn
        {kind, meta, [head | _]} = node, acc when kind in [:def, :defp, :defmacro, :defmacrop] ->
          {node, ["#{kind} #{Macro.to_string(head)} (line #{meta[:line]})" | acc]}

        node, acc ->
          {node, acc}
      end)

    assert defs == [],
           "move the implementation into the concept module that owns it and `defdelegate` " <>
             "to it:\n  " <> Enum.join(Enum.reverse(defs), "\n  ")
  end

  # #740: `Cinder.Catalog` is the facade for code outside the catalog. A concept module calls the
  # module that owns what it needs, so nothing under `lib/cinder/catalog/` calls back up into it.
  test "no catalog module calls the Cinder.Catalog facade" do
    calls =
      for path <- Path.wildcard("lib/cinder/catalog/**/*.ex"),
          call <- facade_calls(path),
          do: "#{path}: Catalog.#{call}"

    assert calls == [],
           "call the concept module that owns the function, not the facade:\n  " <>
             Enum.join(calls, "\n  ")
  end

  defp facade_calls(path) do
    {:ok, ast} = path |> File.read!() |> Code.string_to_quoted()

    {_ast, calls} =
      Macro.prewalk(ast, [], fn
        # `alias Cinder.Catalog.{A, B}` parses as a call to `:{}`; it names submodules only.
        {{:., _, [{:__aliases__, _, aliases}, fun]}, meta, _args} = node, acc
        when aliases in [[:Catalog], [:Cinder, :Catalog]] and fun != :{} ->
          {node, ["#{fun} (line #{meta[:line]})" | acc]}

        # `alias Cinder.Catalog, as: C` would let a call slip past the match above.
        {:alias, meta, [{:__aliases__, _, [:Cinder, :Catalog]} | _]} = node, acc ->
          {node, ["aliased (line #{meta[:line]})" | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(calls)
  end

  # #816: every `CinderWeb` or `Gettext` module a domain module references, with the reason.
  # docs/agents/architecture.md "Translation stays in the web layer" has the rule.
  @allowed_refs %{
    # The supervision tree starts the endpoint and its telemetry. The boot installs the log filter
    # for LiveView crash reports before any child starts (#1851).
    "lib/cinder/application.ex" => [
      "CinderWeb.Endpoint",
      "CinderWeb.Telemetry",
      "CinderWeb.CrashReportFilter"
    ],
    # Composing the body is the email's only render step, in the recipient's locale.
    "lib/cinder/notifier/email.ex" => ["CinderWeb.Gettext", "CinderWeb.LiveHelpers", "Gettext"],
    # A held book's reason, worded in the canonical locale like the rest of the embed.
    "lib/cinder/notifier/discord.ex" => ["CinderWeb.Gettext", "CinderWeb.LiveHelpers", "Gettext"]
  }

  test "a domain module references CinderWeb or Gettext only as @allowed_refs lists" do
    offenders =
      for path <- Path.wildcard("lib/cinder/**/*.ex"),
          {ref, line} <- boundary_refs(path),
          ref not in Map.get(@allowed_refs, path, []),
          do: "#{path}: #{ref} (line #{line})"

    assert offenders == [],
           "the domain calls no CinderWeb module and translates nothing: emit a code or an " <>
             "English msgid and let CinderWeb word it, or add a deliberate exception with its " <>
             "reason to @allowed_refs:\n  " <> Enum.join(offenders, "\n  ")
  end

  test "every @allowed_refs entry is still referenced" do
    stale =
      for {path, refs} <- @allowed_refs,
          found = if(File.exists?(path), do: boundary_refs(path), else: %{}),
          ref <- refs,
          not Map.has_key?(found, ref),
          do: "#{path}: #{ref}"

    assert stale == [],
           "remove these @allowed_refs entries, nothing uses them now:\n  " <>
             Enum.join(stale, "\n  ")
  end

  # Module name => first line it appears on.
  defp boundary_refs(path) do
    {:ok, ast} = path |> File.read!() |> Code.string_to_quoted()

    {_ast, refs} =
      Macro.prewalk(ast, %{}, fn
        # `alias CinderWeb.{A, B}` parses as a call to `:{}`: record each submodule, not the base.
        {{:., _, [{:__aliases__, meta, base}, :{}]}, _, children} = node, acc ->
          names = for {:__aliases__, _, parts} <- children, do: base ++ parts

          if boundary?(base),
            do: {nil, Enum.reduce(names, acc, &put_ref(&2, &1, meta))},
            else: {node, acc}

        {:__aliases__, meta, parts} = node, acc ->
          if boundary?(parts), do: {node, put_ref(acc, parts, meta)}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    refs
  end

  # `Elixir.CinderWeb.Foo` names the same module as `CinderWeb.Foo`.
  defp boundary?(parts),
    do: match?([root | _] when root in [:CinderWeb, :Gettext], unprefixed(parts))

  defp put_ref(acc, parts, meta),
    do: Map.put_new(acc, parts |> unprefixed() |> Enum.join("."), meta[:line])

  defp unprefixed([Elixir | parts]), do: parts
  defp unprefixed(parts), do: parts

  # #740: the CI scripts drive the release over `bin/cinder rpc` with Elixir inside Python
  # strings the compiler never sees, so a rename in `lib/` used to surface only in CI's container
  # job.
  test "every Cinder function the CI scripts call over rpc exists" do
    calls =
      for path <- Path.wildcard(".github/scripts/**/*.py"),
          [_call, module, fun] <-
            Regex.scan(~r/\b(Cinder(?:\.[A-Z]\w*)+)\.([a-z_]\w*[?!]?)\(/, File.read!(path)),
          uniq: true,
          do: {path, module, fun}

    missing =
      for {path, module, fun} <- calls,
          not exported?(Module.concat([module]), String.to_atom(fun)),
          do: "#{path}: #{module}.#{fun}"

    assert calls != []

    assert missing == [],
           "the CI scripts call functions lib/ no longer has; update the rpc strings:\n  " <>
             Enum.join(missing, "\n  ")
  end

  defp exported?(module, fun),
    do: Code.ensure_loaded?(module) and Keyword.has_key?(module.__info__(:functions), fun)

  alias Cinder.Changelog

  # #843: a PR's changelog entry goes in changelog.d/, so two PRs never conflict on CHANGELOG.md.
  # The entries written under [Unreleased] before then stay as they are until the next release
  # folds them; this hash keeps them fixed until then, and that release deletes it.
  @legacy_unreleased_sha256 "1c7a845fd192270e41f13d26bc21d9613ae9cfbd797af21505e993bb6cb085b9"

  test "no PR adds an entry under CHANGELOG.md's [Unreleased]" do
    body = "CHANGELOG.md" |> File.read!() |> Changelog.unreleased()
    hash = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

    assert body == Changelog.note() or hash == @legacy_unreleased_sha256,
           "CHANGELOG.md's [Unreleased] changed. Write the entry as " <>
             "changelog.d/<number>-<slug>.md instead (format: changelog.d/README.md). Only a " <>
             "deliberate edit to an entry from before #843 updates @legacy_unreleased_sha256."
  end

  test "every changelog.d/ fragment folds into a release" do
    problems = Changelog.check(".")

    assert problems == [],
           "a release would refuse these; fix them on this PR:\n  " <>
             Enum.join(problems, "\n  ")
  end

  # `Phoenix.LiveView.TagEngine.Parser`/`Tokenizer` are `@moduledoc false` — private
  # phoenix_live_view API, not a documented contract. If a future phoenix_live_view upgrade
  # changes these token shapes, this test breaks loudly at `mix test` time; that is
  # acceptable — a red test here beats a silently broken guard.
  alias Phoenix.LiveView.TagEngine.Parser

  test "no keyless :for row renders (directly or via a component) a data-poster element" do
    templates = poster_guard_templates()
    poster_components = poster_guard_poster_components(templates)
    offenders = poster_guard_offenders(templates, poster_components)

    poster_callees = Enum.map_join(poster_components, ", ", &"<.#{&1}>")

    assert offenders == [],
           "the following `:for` row(s) render a `data-poster` element — directly or via " <>
             "#{poster_callees} — without an `id`. Under prefers-reduced-motion, on a live " <>
             "insert above a keyless row, a card whose new poster is still loading stays at " <>
             "opacity 1 for one frame, which in Chromium still shows the previous title's " <>
             "poster, before its placeholder or its own poster shows. A keyed row shows the " <>
             "placeholder at once (measured on /library in #1234: keyless 8 of 8 inserts, " <>
             "keyed 0 of 16). Key the row with a stable `id`, the way " <>
             "media_card/detail_poster/thumb_poster and the cast_strip cast list already " <>
             "are:\n" <>
             Enum.map_join(offenders, "\n", fn {file, line, el} -> "  #{file}:#{line} #{el}" end)
  end

  # Every `~H` sigil in `lib/cinder_web/**/*.ex`, as {file, enclosing def/defp name, absolute
  # source line of the sigil's first content line, raw HEEx source}.
  defp poster_guard_templates do
    "lib/cinder_web/**/*.ex"
    |> Path.wildcard()
    |> Enum.flat_map(&poster_guard_sigils/1)
  end

  defp poster_guard_sigils(file) do
    ast = file |> File.read!() |> Code.string_to_quoted!()

    {_ast, sigils} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head, [do: body]]} = node, acc when kind in [:def, :defp] ->
          fun = poster_guard_fun_name(head)

          found =
            body
            |> Macro.prewalk([], fn
              {:sigil_H, meta, [{:<<>>, _, [source]}, _]} = sigil, acc2
              when is_binary(source) ->
                # `meta[:line]` is the `~H"""` line itself; the tokenizer numbers the
                # (already-dedented) sigil content from 1, so a token's absolute source line
                # is `sigil_line + token_relative_line`.
                {sigil, [{file, fun, meta[:line], source} | acc2]}

              other, acc2 ->
                {other, acc2}
            end)
            |> elem(1)

          {node, found ++ acc}

        other, acc ->
          {other, acc}
      end)

    sigils
  end

  defp poster_guard_fun_name({:when, _, [call, _guard]}), do: poster_guard_fun_name(call)
  defp poster_guard_fun_name({name, _, _}) when is_atom(name), do: name

  # `Phoenix.LiveView.TagEngine.Tokenizer` alone chokes on classic EEx tags (`<%= %>`, `<% %>`,
  # `<%!-- --%>`), which this codebase's `~H` sigils use throughout (layouts.ex, settings.ex,
  # book_discovery_live.ex, and others). `Parser.tokenize/2` is what the real HEEx compile path
  # calls: it runs `EEx.tokenize/2` first and only hands the intervening text to the tag
  # tokenizer, interleaving `{:eex, ...}` tokens back in — which we skip like `:text`.
  defp poster_guard_tokenize(source) do
    Parser.tokenize(source,
      tag_handler: Phoenix.LiveView.HTMLEngine,
      file: "nofile",
      indentation: 0
    )
  end

  defp poster_guard_has_attr?(attrs, name), do: Enum.any?(attrs, fn {n, _, _} -> n == name end)

  defp poster_guard_data_poster_tag?({:tag, _name, attrs, _meta}),
    do: poster_guard_has_attr?(attrs, "data-poster")

  defp poster_guard_data_poster_tag?(_token), do: false

  # Pass 1: which function components render `data-poster` in their own template — derived,
  # not hardcoded, so a poster added to a new component later is picked up automatically
  # instead of needing this test to be told about it.
  defp poster_guard_poster_components(templates) do
    templates
    |> Enum.filter(fn {_file, _fun, _sigil_line, source} ->
      source |> poster_guard_tokenize() |> Enum.any?(&poster_guard_data_poster_tag?/1)
    end)
    |> Enum.map(fn {_file, fun, _sigil_line, _source} -> fun end)
    |> Enum.uniq()
  end

  # A remote component tag name is `Alias.segments.fun_name`; only the last segment is the
  # function name that a local `def`/`defp` in the poster set would also be keyed by.
  defp poster_guard_fun_atom(name),
    do: name |> String.split(".") |> List.last() |> String.to_atom()

  # Pass 2: walk each template's tokens with a stack of open `:for`-carrying frames. Whenever
  # a `data-poster` tag or a poster-rendering component call opens, every `:for` frame
  # currently open (including the element itself, if it is the one carrying `:for`) must
  # carry an `id`.
  defp poster_guard_offenders(templates, poster_components) do
    templates
    |> Enum.flat_map(fn {file, _fun, sigil_line, source} ->
      {offenders, _stack} =
        source
        |> poster_guard_tokenize()
        |> Enum.reduce({[], []}, &poster_guard_step(&1, &2, file, sigil_line, poster_components))

      offenders
    end)
    |> Enum.uniq()
  end

  # Self-closing/void elements never push (no `:close` token will ever arrive for them).
  defp poster_guard_step(
         {:close, _type, _name, _meta},
         {offenders, [_current | rest]},
         _file,
         _sigil_line,
         _poster_components
       ) do
    {offenders, rest}
  end

  defp poster_guard_step(
         {type, name, attrs, meta},
         {offenders, stack},
         file,
         sigil_line,
         poster_components
       )
       when type in [:tag, :local_component, :remote_component, :slot] do
    has_for = poster_guard_has_attr?(attrs, ":for")
    has_id = poster_guard_has_attr?(attrs, "id")

    frame = %{
      has_id: has_id,
      line: sigil_line + meta.line,
      element: "<#{meta.tag_name}>"
    }

    for_frames = Enum.filter(stack, & &1.has_for)
    checked = if has_for, do: [Map.put(frame, :has_for, true) | for_frames], else: for_frames

    poster? =
      case type do
        :tag ->
          poster_guard_has_attr?(attrs, "data-poster")

        component when component in [:local_component, :remote_component] ->
          poster_guard_fun_atom(name) in poster_components

        :slot ->
          false
      end

    new_offenders =
      if poster? do
        checked
        |> Enum.reject(& &1.has_id)
        |> Enum.map(&{file, &1.line, &1.element})
      else
        []
      end

    frame = Map.put(frame, :has_for, has_for)
    new_stack = if Map.get(meta, :closing), do: stack, else: [frame | stack]

    {offenders ++ new_offenders, new_stack}
  end

  defp poster_guard_step(_token, acc, _file, _sigil_line, _poster_components), do: acc
end
