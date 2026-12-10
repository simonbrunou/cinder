defmodule Cinder.CodeHealth.ServiceBaseUrlFragmentTest do
  # Req joins a request's path onto `base_url` as text, so a configured service URL with a `#`
  # part takes the path into the fragment (#1323). #1339 cut it in 12 clients, and #1406 had to
  # repeat the cut in the two sign-in clients that #1339 left out (#1414). This fence fails a
  # service URL that reaches a request without `HTTPPolicy.without_fragment/1`.
  #
  # The walk reads each file under `lib/` as Elixir AST. It checks the value of each of these
  # sinks:
  #
  # - a `base_url` pair, as `base_url: value` in a keyword list, a map or a call's arguments, or
  #   as the tuple `{:base_url, value}`;
  # - the argument after a `:base_url` argument of any call, such as
  #   `Keyword.put(opts, :base_url, value)`, its piped form, or the default of
  #   `Keyword.get(config, :base_url, default)`;
  # - the leftmost part of a `url` pair's value that `<>` or string interpolation builds, such as
  #   `url: base_url() <> path` or `url: "#{base}/path"`.
  #
  # A checked value passes when it is a string literal, `nil`, a module attribute, a
  # `HTTPPolicy.without_fragment/1` call (`Cinder.HTTPPolicy` spelled out too, or piped into), or a
  # call to a function of the same file whose every clause returns such a value. A `:base_url`
  # argument in last place is a read, such as `Keyword.get(config, :base_url)`,
  # `config[:base_url]` or `cfg(:base_url)`, and one in a tuple literal names a key, such as a
  # setting's `{Prowlarr, :base_url}` target. One in an unqualified `field` or `validate_change`
  # call, Ecto's schema and changeset macros, names a schema column when it sits where the macro
  # takes the column (`@column_calls`), as `Cinder.Indexers.ConfiguredIndexer` stores a configured
  # indexer's base URL: the request that reads the column is the sink. Such a call with
  # `:base_url` in another place, or a qualified call of either name, such as
  # `Ecto.Changeset.validate_change/3`, fails whole. One before another argument must
  # belong to `put`, `put_new` or `get`; any other call, such as `Keyword.update/4`, fails whole,
  # so a new way to set a base URL needs a rule here first.
  #
  # The head of an unqualified `def`, `defp`, `defmacro` or `defmacrop` is a pattern, which sends
  # no URL. In it the walk skips variables and literals, goes through the tuples, lists, maps,
  # structs and `=`, `|`, `^`, `<>`, `<<>>` and `::` forms that hold them, and walks every other
  # node of a head whole, such as a `\\` default (`def f(o \\ [base_url: url])`), an `unquote`,
  # a macro call in a pattern or a call whose callee is an expression. A head whose name is
  # computed, such as `def unquote(name)(x)`, has its name walked whole and its arguments read as
  # a pattern. A qualified `Kernel.def`, and a `def` piped a `do:` list, are walked whole.
  #
  # In a `when` guard the walk skips a call to a `Kernel` function or macro by its name and
  # arity, such as `:base_url in keys` or `is_binary(u)`, and goes on into its arguments, through
  # a nested `when` and the tuple, map, struct, `<<>>` and `::` forms that hold them. It walks
  # every other guard call whole: a local macro or a `defguard` one, which runs at compile time,
  # a `|>`, whose right side takes one more argument than it shows, a `dbg` with arguments, which
  # runs the `:dbg_callback` an app can configure, an `unquote` and a call whose callee is an
  # expression. In a file with a `use`, an `import` or a `require`, each of which lets a macro of
  # another module run there and import a macro in place of a `Kernel` name, as
  # `use Phoenix.Component` does for `def`, it reads no guard call as a `Kernel` one. It still
  # reads the head of such a replaced `def` as a pattern, though that macro gets the head as code:
  # the walk cannot see what a macro of another module does with it. Nor does it see an `import`
  # that the file builds as data and evaluates, such as `{:import, [], [Bar]}` passed to
  # `Code.eval_quoted/3` with the `def` it guards: it reads that guard's `Kernel` calls as such.
  #
  # Forms the walk does not follow include, and passes unchecked: a URL joined onto a path before
  # it reaches a sink, through a variable or a function's argument (LibreTranslate's
  # `translate_all/3` gets its `url` so); a URL that `URI.merge/2`, `URI.append_path/2` or
  # `Path.join/2` builds; a `url` value that is a plain variable or call, which Req sends whole
  # and without its fragment; a `:base_url` inside a list argument, such as
  # `Keyword.take(config, [:base_url])` piped into `Req.new/1`. Two safe forms fail, since the walk
  # cannot read them:
  # `HTTPPolicy.without_fragment/1` under another alias, and a function of another module that
  # returns the URL.
  use Cinder.CodeHealthCase, async: true

  @http_policy [[:HTTPPolicy], [:Cinder, :HTTPPolicy], [:"Elixir", :Cinder, :HTTPPolicy]]
  # The calls whose argument after `:base_url` is the value they set or default to.
  @value_calls [:put, :put_new, :get]
  # The Ecto calls in which `:base_url` names a schema column, with the argument indexes that take
  # the column: `field :base_url, ...`, piped `validate_change(:base_url, f)` and
  # `validate_change(changeset, :base_url, f)`.
  @column_calls %{field: [0], validate_change: [0, 1]}
  @def_kinds [:def, :defp, :defmacro, :defmacrop]
  # The forms a function head's pattern builds a value with: a tuple, a map, a struct, a match, a
  # list tail, a pin, a string prefix, a binary, a binary segment and a module alias.
  @pattern_forms [:{}, :%{}, :%, :=, :|, :^, :<>, :<<>>, :"::", :__aliases__]
  # The forms a guard goes through that are not `Kernel` calls: a nested `when`, a tuple, a map, a
  # struct, a binary and a binary segment.
  @guard_forms [:when, :{}, :%{}, :%, :<<>>, :"::"]
  # Each `{name, arity}` of a `Kernel` function or macro but `|>`, whose right side takes one more
  # argument than it shows, and `dbg/1` and `dbg/2`, which run the `:dbg_callback` an app can
  # configure.
  @kernel_calls MapSet.difference(
                  MapSet.new(Kernel.__info__(:functions) ++ Kernel.__info__(:macros)),
                  MapSet.new([{:|>, 2}, {:dbg, 1}, {:dbg, 2}])
                )

  test "every service base URL in lib/ reaches a request through HTTPPolicy.without_fragment/1" do
    scans =
      for path <- Path.wildcard("lib/**/*.ex"),
          do: {path, path |> File.read!() |> scan()}

    # A walk that matched no sink would pass the check below on nothing.
    assert Enum.sum_by(scans, fn {_path, scan} -> scan.sinks end) >= 20

    failures =
      for {path, scan} <- scans, {line, form} <- scan.failures, do: "#{path}:#{line}: #{form}"

    assert failures == [],
           "These service URLs can reach a request with their `#` part, which takes the " <>
             "request's path into the fragment:\n" <>
             Enum.join(failures, "\n") <>
             "\nPass the configured URL through HTTPPolicy.without_fragment/1 where the " <>
             "request reads it, as Cinder.Library.MediaServer.Jellyfin's req/1 does (#1414)."
  end

  test "the walk checks each sink form and passes each allowed value" do
    source = ~S'''
    defmodule M do
      alias Cinder.HTTPPolicy

      @default "http://default"

      def a(c), do: Req.new(base_url: HTTPPolicy.without_fragment(c[:url]))
      def b(c), do: [base_url: c |> Keyword.get(:url) |> HTTPPolicy.without_fragment()]
      def c(c), do: [base_url: Cinder.HTTPPolicy.without_fragment(c)]
      def d, do: [base_url: @default, other: "x"]
      def e, do: [base_url: "http://literal", url: nil]
      def f(c), do: Keyword.get(c, :base_url, @default)
      def g(c), do: [base_url: helper(c)]
      def h(c), do: [url: helper(c) <> "/path"]
      def i, do: %{url: @default <> "/a" <> "/b", other: [url: (@default <> "/a") <> "/b"]}
      def j(c), do: [url: "#{helper(c)}/path"]
      def k(c), do: {Prowlarr, :base_url} && {"url", :base_url, "URL"} && c[:base_url] && cfg(:base_url)
      def l(c), do: [url: c, base_url: nil]
      def m, do: [url: "/path"]

      defp helper(c) when is_list(c), do: HTTPPolicy.without_fragment(c[:base_url])
      defp helper(_c), do: @default
      def n(c), do: [base_url: block(c)]

      defp block(c) do
        url = c[:base_url]
        HTTPPolicy.without_fragment(url)
      end

      field :base_url, :string
      def o(cs), do: cs |> validate_change(:base_url, &check/2)
      def p(cs), do: validate_change(cs, :base_url, &check/2)
    end
    '''

    assert scan(source) == %{sinks: 13, failures: []}
  end

  test "the walk fails each sink form whose value skips without_fragment/1" do
    source = ~S'''
    defmodule M do
      def a(c), do: Req.new(base_url: c[:url])
      def b(url), do: [base_url: url]
      def c(c), do: [{:base_url, Keyword.get(c, :url)}]
      def d(o, u), do: Keyword.put(o, :base_url, u)
      def e(o, u), do: o |> Keyword.put_new(:base_url, u)
      def f(c, d), do: Keyword.get(c, :base_url, d)
      def g(c), do: [url: base() <> "/x"]
      def h(c), do: [url: c[:base_url] <> "/x"]
      def i(c), do: %{url: "#{c}/path"}
      def j(c), do: Req.merge(Req.new(), url: mixed(c) <> "/x")

      def k(c),
        do: [
          base_url:
            Other.without_fragment(
              c
            )
        ]

      defp base, do: Application.get_env(:cinder, :url)
      defp mixed(:a), do: "http://a"
      defp mixed(c), do: c
      def l(c), do: [base_url: loop(c)]
      defp loop(c), do: loop(c)
      def m(c), do: [base_url: imported(c)]
      def n(c), do: [base_url: guarded(c)]
      defp guarded(c) when is_binary(c), do: c
      defp guarded(_c), do: "http://x"
    end
    '''

    assert scan(source) == %{
             sinks: 14,
             failures: [
               {2, "base_url: c[:url]"},
               {3, "base_url: url"},
               {4, "base_url: Keyword.get(c, :url)"},
               {5, "base_url: u"},
               {6, "base_url: u"},
               {7, "base_url: d"},
               {8, "url: base() <> \"/x\""},
               {9, "url: c[:base_url] <> \"/x\""},
               {10, "url: \"\#{c}/path\""},
               {11, "url: mixed(c) <> \"/x\""},
               {16, "base_url: Other.without_fragment(c)"},
               {24, "base_url: loop(c)"},
               {26, "base_url: imported(c)"},
               {27, "base_url: guarded(c)"}
             ]
           }
  end

  test "the walk skips a sink in a comment or a string, and fails a call it cannot read" do
    source = ~S'''
    defmodule M do
      # [base_url: url]
      @doc """
      Req.new(base_url: url)
      """
      def a(url), do: "base_url: #{url}" && :ok
      def b(o, f), do: Keyword.update(o, :base_url, "x", f)
      def c(o), do: Keyword.take(o, [:base_url]) && o == :base_url
      def d(cs, f), do: Ecto.Changeset.validate_change(cs, :base_url, f)
      def e(u), do: Other.field(:base_url, u)
      def f(u), do: field(:other, :base_url, u)
      def g(cs, f), do: validate_change(cs, :other, :base_url, f)
    end
    '''

    assert scan(source) == %{
             sinks: 5,
             failures: [
               {7, "Keyword.update(o, :base_url, \"x\", f)"},
               {9, "Ecto.Changeset.validate_change(cs, :base_url, f)"},
               {10, "Other.field(:base_url, u)"},
               {11, "field(:other, :base_url, u)"},
               {12, "validate_change(cs, :other, :base_url, f)"}
             ]
           }
  end

  # A function head is a pattern, which a call's value is matched against, so no sink sits in
  # it. Each other node in the head, such as a `\\` default, an `unquote`, a macro call in a
  # pattern or a computed function name, can run code, and the walk checks it once, a default
  # nested in another default included.
  test "the walk skips a function head's patterns and guard and checks each value in it" do
    source = ~S'''
    defmodule M do
      defp a({:base_url, :base_url_scheme}, _e), do: :ok
      def b(:base_url, value), do: value
      defp c(%{base_url: url}) when :base_url != url, do: url
      defmacro d(base_url: u), do: u
      def e(o \\ [base_url: Application.get_env(:cinder, :url)]), do: o
      def f(o \\ [base_url: "http://x"]), do: o
      defmacrop g(:base_url, u \\ Keyword.put([], :base_url, x)), do: u
      def h(a \\ [base_url: u1], b \\ [base_url: u2])
      def i(unquote([base_url: u3])), do: :ok
      def j(o \\ quote(do: def(k(p \\ [base_url: u4]), do: p))), do: o
      Kernel.def(l(:base_url, v), do: v)
      def m(unquote_splicing([[base_url: u5]])), do: :ok
      f(c) |> def(do: [base_url: c])
      def o(x) when Kernel.unquote(elem({:is_binary, [base_url: u6]}, 0))(x), do: x
      def p(Kernel.unquote(elem({:<>, [base_url: u7]}, 0))("http", rest)), do: rest
      def q(my_macro(base_url: u8)), do: :ok
      def unquote(Keyword.put([], :base_url, z))(v), do: v
      def r(x) when unquote(unquote([base_url: u9])), do: x
      def unquote({:s, [base_url: u10], []}), do: :ok
    end
    '''

    assert scan(source) == %{
             sinks: 16,
             failures: [
               {6, "base_url: Application.get_env(:cinder, :url)"},
               {8, "base_url: x"},
               {9, "base_url: u1"},
               {9, "base_url: u2"},
               {10, "base_url: u3"},
               {11, "base_url: u4"},
               {12, "l(:base_url, v)"},
               {13, "base_url: u5"},
               {14, "base_url: c"},
               {15, "base_url: u6"},
               {16, "base_url: u7"},
               {17, "base_url: u8"},
               {18, "base_url: z"},
               {19, "base_url: u9"},
               {20, "base_url: u10"}
             ]
           }

    # Each guard sits on line 2 of its own module. A guard call outside `Kernel`, a `|>`, a `dbg`
    # and every guard call of a file with a `use`, an `import` or a `require` are walked whole;
    # any other `Kernel` call and the literal forms it compares are skipped.
    for {clause, failures} <- [
          {"def h(u) when my_guard(base_url: u), do: u", [{2, "base_url: u"}]},
          {"def h(u) when is_binary(u) when my_guard(base_url: u), do: u", [{2, "base_url: u"}]},
          {"def h(u) when to_string(u, base_url: v), do: u", [{2, "base_url: v"}]},
          {"def h(u) when u |> is_struct(Foo, base_url: v), do: u", [{2, "base_url: v"}]},
          {"def h(u) when is_binary(base_url: u), do: u\n  use Foo", [{2, "base_url: u"}]},
          {"def h(u) when is_binary(base_url: u), do: u\n  import Foo", [{2, "base_url: u"}]},
          {"def h(u) when is_binary(base_url: u), do: u\n  require Foo", [{2, "base_url: u"}]},
          {"def h(u) when is_binary(base_url: u), do: u\n  Kernel.use Foo", [{2, "base_url: u"}]},
          {"def h(u) when is_binary(base_url: u), do: u\n  Foo |> use()", [{2, "base_url: u"}]},
          {"def h(u) when is_binary(base_url: u), do: u\n  Foo |> import()",
           [{2, "base_url: u"}]},
          {"def h(u) when is_binary(base_url: u), do: u\n  Foo |> use", [{2, "base_url: u"}]},
          {"def h(u) when is_binary(base_url: u), do: u\n  Foo |> Kernel.require()",
           [{2, "base_url: u"}]},
          {"def h(u) when dbg(base_url: u), do: u", [{2, "base_url: u"}]},
          {"def h(u) when dbg(u, base_url: v), do: u", [{2, "base_url: v"}]},
          {"def h(u) when is_binary(base_url: u), do: u", []},
          {"def h(m) when m == %{base_url: :x}, do: m", []},
          {"def h(m) when m == %URI{host: [base_url: :x]}, do: m", []},
          {"defp c(%{base_url: url}) when :base_url != url, do: url", []},
          {"def h(m) when is_map(m) when m == %{base_url: :x}, do: m", []},
          {"def h(t) when t == {:a, :b, [base_url: :x]}, do: t", []},
          {~S|def h(b) when b == <<:base_url, "a">>, do: b|, []},
          {"def h(b) when b == <<:base_url::binary>>, do: b", []}
        ] do
      source = "defmodule M do\n  #{clause}\nend\n"
      assert scan(source) == %{sinks: length(failures), failures: failures}, clause
    end
  end

  # Each form the header says the walk does not follow: `a` to `e` and `h` keep the fragment and
  # pass, and `f` and `g` cut it or may, and fail.
  test "the walk passes the forms it does not follow and fails an alias or module it cannot read" do
    source = ~S'''
    defmodule M do
      alias Cinder.HTTPPolicy, as: Policy

      def a(c), do: send_to(c[:url] <> "/translate")
      defp send_to(url), do: Req.new(url: url)
      def b(c), do: Req.new(url: URI.merge(c[:url], "/x"))
      def c(c), do: Req.new(url: URI.append_path(URI.parse(c[:url]), "/x"))
      def d(c), do: Req.new(url: Path.join(c[:url], "x"))
      def e(c), do: Req.new(url: c[:url])
      def f(c), do: Req.new(base_url: Policy.without_fragment(c[:url]))
      def g, do: Req.new(base_url: Other.url())
      def h(c), do: c |> Keyword.take([:base_url]) |> Req.new()
    end
    '''

    assert %{failures: failures} = scan(source)
    assert Enum.map(failures, &elem(&1, 0)) == [10, 11]
  end

  # The done-when of #1414: each sign-in client, its cut removed, fails the walk.
  test "the walk fails each sign-in client with its without_fragment/1 call removed" do
    for {path, cut, uncut} <- [
          {"lib/cinder/accounts/jellyfin_auth/http.ex",
           "base_url: HTTPPolicy.without_fragment(url)", "base_url: url"},
          {"lib/cinder/accounts/plex_auth/http.ex", "base_url: HTTPPolicy.without_fragment(url)",
           "base_url: url"}
        ] do
      source = File.read!(path)
      assert scan(source).failures == [], path

      mutant = String.replace(source, cut, uncut)
      assert mutant != source, path
      assert Enum.map(scan(mutant).failures, &elem(&1, 1)) == ["base_url: url"], path
    end
  end

  # The number of sinks in the parsed source and `{line, form}` for each one the rules do not pass.
  # A string's contents and a comment are not code.
  defp scan(source) do
    {:ok, ast} = Code.string_to_quoted(source)
    scope = %{functions: functions(ast), kernel_calls: kernel_calls(ast)}

    {_ast, acc} = Macro.prewalk(ast, %{sinks: 0, failures: []}, &visit(&1, &2, scope))
    %{acc | failures: acc.failures |> Enum.reverse() |> Enum.uniq()}
  end

  # A function head is a pattern: the walk goes on into each node of it head_nodes/2 takes and
  # the body.
  defp visit({kind, meta, [head | rest]}, acc, scope) when kind in @def_kinds,
    do: {{kind, meta, [head_nodes(head, scope.kernel_calls) | rest]}, acc}

  # A pair `{:base_url, value}`: a keyword entry, a map entry or a tuple literal.
  defp visit({:base_url, value} = node, acc, scope) do
    form = "base_url: #{Macro.to_string(value)}"
    {node, check(acc, value, form, line(value), scope.functions)}
  end

  defp visit({:url, value} = node, acc, scope) do
    case leftmost(value) do
      {:ok, left} ->
        form = "url: #{Macro.to_string(value)}"
        {node, check(acc, left, form, line(value), scope.functions)}

      :error ->
        {node, acc}
    end
  end

  # A call with a `:base_url` argument. In last place it is a read, a tuple literal names a key,
  # such as a setting slot `{"url", :base_url, "URL"}`, and one of @column_calls names a column.
  # Before another argument, the call must be one of @value_calls, and that argument is the sink;
  # any other call fails whole.
  defp visit({call, meta, args} = node, acc, scope) when is_list(args) do
    case Enum.find_index(args, &(&1 == :base_url)) do
      nil ->
        {node, acc}

      index when index == length(args) - 1 or call == :{} ->
        {node, acc}

      index when is_atom(call) and is_map_key(@column_calls, call) ->
        if index in Map.fetch!(@column_calls, call),
          do: {node, acc},
          else: {node, fail_whole(acc, node, meta)}

      index ->
        line = Keyword.get(meta, :line)

        if call_name(call) in @value_calls do
          value = Enum.at(args, index + 1)
          {node, check(acc, value, "base_url: #{Macro.to_string(value)}", line, scope.functions)}
        else
          {node, fail_whole(acc, node, meta)}
        end
    end
  end

  defp visit(node, acc, _scope), do: {node, acc}

  # The nodes of a function head the walk goes on into: those of its guard, when it has one, and
  # those of the rest.
  defp head_nodes({:when, _, [call, guard]}, kernel_calls),
    do: head_nodes(call, kernel_calls) ++ guard_values(guard, kernel_calls)

  defp head_nodes(head, _kernel_calls), do: head_values(head)

  # The nodes of an unguarded head the walk goes on into. It skips variables and literals and goes
  # through each @pattern_forms node, list and pair. It takes every other node whole and does not
  # descend into it, so the main walk counts a default nested in one once. A head the code builds,
  # such as `def unquote({:name, [], []})`, is taken whole.
  defp head_values({:unquote, _, [_]} = head), do: [head]

  defp head_values({name, _, args}) when is_atom(name) and is_list(args),
    do: Enum.flat_map(args, &pattern_values/1)

  defp head_values({name, _, context}) when is_atom(name) and is_atom(context), do: []

  # A name the head computes, such as `def unquote(name)(x)`.
  defp head_values({name, _, args}) when is_list(args),
    do: [name | Enum.flat_map(args, &pattern_values/1)]

  # Any other first argument, such as the `do:` list of a piped `x |> def(do: body)`.
  defp head_values(head), do: [head]

  defp pattern_values({:\\, _, [pattern, default]}), do: pattern_values(pattern) ++ [default]

  defp pattern_values({form, _, args}) when form in @pattern_forms and is_list(args),
    do: Enum.flat_map(args, &pattern_values/1)

  defp pattern_values({name, _, context}) when is_atom(name) and is_atom(context), do: []
  defp pattern_values({left, right}), do: pattern_values(left) ++ pattern_values(right)
  defp pattern_values(list) when is_list(list), do: Enum.flat_map(list, &pattern_values/1)

  defp pattern_values(literal) when is_atom(literal) or is_number(literal) or is_binary(literal),
    do: []

  defp pattern_values(node), do: [node]

  # The walk skips a guard's call to one of `kernel_calls`, which tests its arguments, such as
  # `:base_url in keys`, and goes on into the arguments and through each @guard_forms node. It
  # takes whole every other call: a local macro or a `defguard` one, a `|>`, an `unquote`, an
  # `unquote_splicing` and a call whose callee is an expression, such as `Kernel.unquote(f)(x)`.
  defp guard_values(guard, kernel_calls) do
    {_guard, values} =
      Macro.prewalk(guard, [], fn
        {form, _, args} = node, values when form in @guard_forms and is_list(args) ->
          {node, values}

        {name, _, args} = node, values when is_atom(name) and is_list(args) ->
          if MapSet.member?(kernel_calls, {name, length(args)}),
            do: {node, values},
            else: {nil, [node | values]}

        {_callee, _, args} = node, values when is_list(args) ->
          {nil, [node | values]}

        node, values ->
          {node, values}
      end)

    Enum.reverse(values)
  end

  # The `Kernel` calls a guard of the source makes: none when the source holds a `use`, an
  # `import` or a `require`, written plain, qualified such as `Kernel.use Foo` or piped such as
  # `Foo |> use()` or `Foo |> use`, since each lets a macro of another module run in the source,
  # and that macro can import a macro in place of a `Kernel` name. Any node of one of those names
  # counts, a variable included.
  defp kernel_calls(ast) do
    {_ast, imports?} =
      Macro.prewalk(ast, false, fn
        {call, _, _} = node, imports? ->
          {node, imports? or call_name(call) in [:use, :import, :require]}

        node, imports? ->
          {node, imports?}
      end)

    if imports?, do: MapSet.new(), else: @kernel_calls
  end

  defp fail_whole(acc, node, meta) do
    failure = {Keyword.get(meta, :line), Macro.to_string(node)}
    %{acc | sinks: acc.sinks + 1, failures: [failure | acc.failures]}
  end

  defp call_name({:., _, [_module, name]}), do: name
  defp call_name(name), do: name

  defp check(acc, value, form, line, functions) do
    acc = %{acc | sinks: acc.sinks + 1}

    if allowed?(value, functions, MapSet.new()),
      do: acc,
      else: %{acc | failures: [{line, form} | acc.failures]}
  end

  defp allowed?(value, _functions, _seen) when is_binary(value) or is_nil(value), do: true
  defp allowed?({:@, _, [{name, _, nil}]}, _functions, _seen) when is_atom(name), do: true

  defp allowed?({{:., _, [{:__aliases__, _, module}, :without_fragment]}, _, [_url]}, _, _)
       when module in @http_policy,
       do: true

  defp allowed?(
         {:|>, _, [_url, {{:., _, [{:__aliases__, _, module}, :without_fragment]}, _, []}]},
         _,
         _
       )
       when module in @http_policy,
       do: true

  defp allowed?({name, _, args}, functions, seen) when is_atom(name) and is_list(args) do
    key = {name, length(args)}

    case Map.fetch(functions, key) do
      {:ok, bodies} ->
        not MapSet.member?(seen, key) and
          Enum.all?(bodies, &allowed?(&1, functions, MapSet.put(seen, key)))

      :error ->
        false
    end
  end

  defp allowed?(_value, _functions, _seen), do: false

  # The leftmost operand of a `<>` chain or the first part of an interpolated string, which holds
  # the URL a path is joined onto. Any other value is sent whole.
  defp leftmost({:<>, _, [left, _right]}), do: {:ok, leftmost_part(left)}

  defp leftmost({:<<>>, _, [first | _rest]}) when not is_binary(first),
    do: {:ok, interpolated(first)}

  defp leftmost(_value), do: :error

  defp leftmost_part({:<>, _, [left, _right]}), do: leftmost_part(left)
  defp leftmost_part(value), do: value

  defp interpolated({:"::", _, [{{:., _, [Kernel, :to_string]}, _, [value]}, _type]}), do: value
  defp interpolated(value), do: value

  # `{name, arity} => [last expression of each clause]` for each `def` and `defp` of the source.
  defp functions(ast) do
    {_ast, functions} =
      Macro.prewalk(ast, %{}, fn
        {kind, _, [head, [do: body]]} = node, functions when kind in [:def, :defp] ->
          case signature(head) do
            {:ok, key} -> {node, Map.update(functions, key, [last(body)], &(&1 ++ [last(body)]))}
            :error -> {node, functions}
          end

        node, functions ->
          {node, functions}
      end)

    functions
  end

  defp signature({:when, _, [head, _guard]}), do: signature(head)

  defp signature({name, _, params}) when is_atom(name),
    do: {:ok, {name, length(List.wrap(params))}}

  defp signature(_head), do: :error

  defp last({:__block__, _, [_ | _] = expressions}), do: List.last(expressions)
  defp last(expression), do: expression

  defp line({_, meta, _}) when is_list(meta), do: Keyword.get(meta, :line)
  defp line(_value), do: nil
end
