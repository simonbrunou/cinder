defmodule Cinder.CodeHealth.ScriptCallsTest do
  # The `.exs` scripts under scripts/ and .github/scripts/ are never compiled with the app, so a
  # call in one to a removed or re-aritied Cinder function stays until someone runs the script.
  # On #1801 `scripts/dev-native-search.exs` still called `Indexers.delete/2` after the change to
  # `delete/3`. This fence parses each script, resolves its `alias` lines, and checks each remote
  # call into a `Cinder` or `CinderWeb` module against the compiled code: a plain call, a call
  # piped into, and a `&Mod.fun/n` capture. Forms the walk does not follow include: a call through
  # a variable or `__MODULE__`, `apply/3`, a call written inside a string, a function brought in
  # by `import`, an `alias` with an option beside `as:`, `require ..., as:`, and an alias's
  # lexical scope, since the walk applies each alias to the whole file.
  use Cinder.CodeHealthCase, async: true

  @globs ["scripts/**/*.exs", ".github/scripts/**/*.exs"]

  test "every Cinder function a script calls exists with that arity" do
    files = @globs |> Enum.flat_map(&Path.wildcard/1) |> Enum.sort()
    assert files != []

    missing = for file <- files, call <- file |> File.read!() |> missing(), do: "#{file}:#{call}"

    assert missing == [], "These scripts call no such function:\n" <> Enum.join(missing, "\n")
  end

  test "a plain call counts by its arity, and a call outside Cinder or in a string does not" do
    source = """
    Cinder.Repo.all(:a)
    Cinder.Repo.all(:a, :b, :c)
    Cinder.Repo.all(
      :a,
      :b,
      :c
    )
    Enum.nope(:a)
    IO.puts("Cinder.Repo.all(:a, :b, :c)")
    # Cinder.Repo.all(:a, :b, :c)
    Elixir.Cinder.Repo.all(:a, :b, :c)
    """

    assert missing(source) ==
             ["2 Cinder.Repo.all/3", "3 Cinder.Repo.all/3", "11 Cinder.Repo.all/3"]
  end

  test "a piped call counts its left side, also inside a chain" do
    source = """
    :a |> Cinder.Repo.all()
    :a |> Cinder.Repo.all(:b, :c)
    :a |> Cinder.Repo.all() |> Cinder.Repo.all(:b, :c)
    """

    assert missing(source) == ["2 Cinder.Repo.all/3", "3 Cinder.Repo.all/3"]
  end

  test "a capture counts by its written arity" do
    source = """
    f = &Cinder.Repo.all/1
    g = &Cinder.Repo.all/3
    """

    assert missing(source) == ["2 Cinder.Repo.all/3"]
  end

  test "a call through an alias, an alias group or an as: alias resolves to its module" do
    source = """
    alias Cinder.Repo
    alias Cinder.{Accounts, Catalog}
    alias Cinder.Indexers, as: Idx
    Repo.all(:a, :b, :c)
    Accounts.no_such_function(:a)
    Catalog.no_such_function(:a)
    Idx.no_such_function(:a)
    alias Cinder, as: C
    alias C.Books, as: B
    alias C.{Download}
    alias C.Library
    B.no_such_function(:a)
    Download.no_such_function(:a)
    Library.no_such_function(:a)
    """

    assert missing(source) == [
             "4 Cinder.Repo.all/3",
             "5 Cinder.Accounts.no_such_function/1",
             "6 Cinder.Catalog.no_such_function/1",
             "7 Cinder.Indexers.no_such_function/1",
             "12 Cinder.Books.no_such_function/1",
             "13 Cinder.Download.no_such_function/1",
             "14 Cinder.Library.no_such_function/1"
           ]
  end

  test "the forms the header names as missed pass, and an alias reaches calls above it" do
    source = """
    Late.all(:a, :b, :c)
    mod = Cinder.Repo
    mod.all(:a, :b, :c)
    __MODULE__.all(:a, :b, :c)
    apply(Cinder.Repo, :all, [:a, :b, :c])
    import Cinder.Repo
    all(:a, :b, :c)
    alias Cinder.Accounts, as: Acc, warn: false
    Acc.no_such_function(:a)
    require Cinder.Catalog, as: Cat
    Cat.no_such_function(:a)
    alias Cinder.Repo, as: Late
    """

    assert missing(source) == ["1 Cinder.Repo.all/3"]
  end

  test "a CinderWeb call counts too" do
    assert missing("CinderWeb.Endpoint.no_such_function(:a)\n") ==
             ["1 CinderWeb.Endpoint.no_such_function/1"]
  end

  # "<line> <Mod>.<fun>/<arity>" for each Cinder call in `source` that no compiled module has.
  defp missing(source) do
    for {mod, fun, arity, line} <- calls(source),
        not exported?(mod, fun, arity),
        do: "#{line} #{inspect(mod)}.#{fun}/#{arity}"
  end

  defp exported?(mod, fun, arity) do
    Code.ensure_loaded?(mod) and
      (function_exported?(mod, fun, arity) or macro_exported?(mod, fun, arity))
  end

  defp calls(source) do
    ast = Code.string_to_quoted!(source, columns: false)
    aliases = collect_aliases(ast)

    {_ast, acc} =
      Macro.prewalk(ast, [], fn
        # `alias Cinder.{A, B}` parses as a call to `Cinder.{}`; collect_aliases/1 reads it.
        {:alias, _, _}, acc ->
          {nil, acc}

        {:|>, _, [lhs, {{:., m, [{:__aliases__, _, parts}, fun]}, _, args}]}, acc
        when is_atom(fun) and is_list(args) ->
          # The left side goes back in a block, so the walk matches it as a node too.
          {{:__block__, [], [lhs | args]},
           record_call(acc, aliases, parts, fun, length(args) + 1, m)}

        {:&, _, [{:/, _, [{{:., m, [{:__aliases__, _, parts}, fun]}, _, []}, arity]}]}, acc
        when is_integer(arity) ->
          {nil, record_call(acc, aliases, parts, fun, arity, m)}

        {{:., m, [{:__aliases__, _, parts}, fun]}, _, args} = node, acc
        when is_atom(fun) and is_list(args) ->
          {node, record_call(acc, aliases, parts, fun, length(args), m)}

        node, acc ->
          {node, acc}
      end)

    acc |> Enum.reverse() |> Enum.sort_by(&elem(&1, 3))
  end

  defp record_call(acc, aliases, parts, fun, arity, meta) do
    case resolve(aliases, parts) do
      [root | _] = parts when root in [:Cinder, :CinderWeb] ->
        [{Module.concat(parts), fun, arity, meta[:line]} | acc]

      _ ->
        acc
    end
  end

  # The full name of `parts`, through the aliases collected so far.
  defp resolve(_aliases, [:"Elixir" | rest]), do: rest
  defp resolve(aliases, [first | rest]), do: Map.get(aliases, first, [first]) ++ rest

  defp collect_aliases(ast) do
    {_ast, acc} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, leaves} | _]} = node, acc ->
          base = resolve(acc, base)

          {node,
           Enum.reduce(leaves, acc, fn {:__aliases__, _, leaf}, a ->
             Map.put(a, List.last(leaf), base ++ leaf)
           end)}

        {:alias, _, [{:__aliases__, _, parts}, [as: {:__aliases__, _, [as]}]]} = node, acc ->
          {node, Map.put(acc, as, resolve(acc, parts))}

        {:alias, _, [{:__aliases__, _, parts}]} = node, acc ->
          {node, Map.put(acc, List.last(parts), resolve(acc, parts))}

        node, acc ->
          {node, acc}
      end)

    acc
  end
end
