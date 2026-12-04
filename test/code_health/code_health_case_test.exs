defmodule Cinder.CodeHealth.CodeHealthCaseTest do
  # Every fence module uses `Cinder.CodeHealthCase`, whose `timeout: 300_000` tag replaces
  # ExUnit's 60 s default, since a loaded host or CI runner ran whole-tree scans past that
  # default (#2052). A fence module that uses `ExUnit.Case` directly runs under the default or a
  # `--timeout` value instead, so this fence refuses it. It reads the fence paths from
  # `@fence_paths` in `Cinder.TestPartitions`, the paths a partitioned `mix test` runs alone
  # before the partitions.
  use Cinder.CodeHealthCase, async: true

  @partitions "test/support/test_partitions.ex"
  @template [:Cinder, :CodeHealthCase]

  test "every fence module uses Cinder.CodeHealthCase" do
    files = @partitions |> File.read!() |> fence_paths() |> fence_files()

    assert "test/code_health_test.exs" in files
    assert Path.relative_to_cwd(__ENV__.file) in files

    offenders = for path <- files, offender <- offenders(path, File.read!(path)), do: offender

    assert offenders == [],
           "These fence files hold a module that does not use Cinder.CodeHealthCase, so its " <>
             "tests run under ExUnit's 60 s default or the --timeout value:\n" <>
             Enum.join(offenders, "\n") <>
             "\nWrite `use Cinder.CodeHealthCase, async: ...` instead of `use ExUnit.Case` " <>
             "(docs/agents/testing.md \"The fence run\")."
  end

  test "a module that uses the template tags each test with a 300,000 ms timeout", context do
    assert context.timeout == 300_000
  end

  test "fence_paths/1 reads the one @fence_paths list of TestPartitions" do
    assert @partitions |> File.read!() |> fence_paths() ==
             ["test/code_health_test.exs", "test/code_health"]
  end

  test "a source with no @fence_paths, two, or one that is not a list of strings raises" do
    attributes = [
      ~S'@other ["a"]',
      ~S'@fence_paths ["a"]
  @fence_paths ["b"]',
      ~S'@fence_paths ~w(a b)',
      ~S'@fence_paths []',
      ~S'@fence_paths ["a", @other]'
    ]

    for attribute <- attributes do
      assert_raise RuntimeError, ~r/expected one @fence_paths attribute holding a list of/, fn ->
        fence_paths("defmodule M do\n  #{attribute}\nend")
      end
    end
  end

  @tag :tmp_dir
  test "a fence directory gives each test file under it, nested ones too", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "nested"))

    for name <- ["a_test.exs", "nested/b_test.exs", "helper.exs", "c_test.ex"],
        do: File.write!(Path.join(dir, name), "")

    single = Path.join(dir, "a_test.exs")

    assert fence_files([dir]) == [single, Path.join(dir, "nested/b_test.exs")]
    assert fence_files([Path.join(dir, "helper.exs")]) == [Path.join(dir, "helper.exs")]
  end

  test "a fence path that does not exist raises" do
    assert_raise RuntimeError, ~r/missing_fences: no such fence file or directory/, fn ->
      fence_files(["missing_fences"])
    end
  end

  test "a module that uses ExUnit.Case directly fails, naming the file" do
    source = ~S'''
    defmodule M do
      use ExUnit.Case, async: true
    end
    '''

    assert offenders("test/code_health/m_test.exs", source) ==
             ["test/code_health/m_test.exs: M does not use Cinder.CodeHealthCase"]
  end

  test "a module that uses the template passes, also with the use split across lines" do
    source = ~S'''
    defmodule M do
      use Cinder.CodeHealthCase, async: false

      test "t", do: :ok
    end
    '''

    split = ~S'''
    defmodule M do
      use(
        Cinder.CodeHealthCase,
        async: true
      )
    end
    '''

    assert offenders("m_test.exs", source) == []
    assert offenders("m_test.exs", split) == []
  end

  test "a comment that spells the template's use is not the module's own use" do
    source = ~S'''
    defmodule M do
      # use Cinder.CodeHealthCase, async: true
      use ExUnit.Case, async: true
    end
    '''

    assert offenders("m_test.exs", source) == ["m_test.exs: M does not use Cinder.CodeHealthCase"]
  end

  test "a fixture string that spells a use is not the module's own use" do
    passes = ~S'''
    defmodule M do
      use Cinder.CodeHealthCase, async: true

      @fixture """
      defmodule F do
        use ExUnit.Case, async: true
        use Cinder.DataCase
      end
      """
    end
    '''

    fails = ~S'''
    defmodule M do
      use ExUnit.Case, async: true

      @fixture "use Cinder.CodeHealthCase, async: true"
    end
    '''

    assert offenders("m_test.exs", passes) == []
    assert offenders("m_test.exs", fails) == ["m_test.exs: M does not use Cinder.CodeHealthCase"]
  end

  test "a use inside a test body is not the module's own use" do
    source = ~S'''
    defmodule M do
      use ExUnit.Case

      test "t" do
        quote do
          use Cinder.CodeHealthCase
        end
      end
    end
    '''

    assert offenders("m_test.exs", source) == ["m_test.exs: M does not use Cinder.CodeHealthCase"]
  end

  test "each module of a file is checked" do
    source = ~S'''
    defmodule A do
      use Cinder.CodeHealthCase
    end

    defmodule B do
      use ExUnit.Case
    end
    '''

    assert offenders("m_test.exs", source) == ["m_test.exs: B does not use Cinder.CodeHealthCase"]
  end

  test "a file that defines no module or does not parse fails, naming the file" do
    assert offenders("m_test.exs", "") == ["m_test.exs: defines no module"]
    assert offenders("m_test.exs", "# none\n") == ["m_test.exs: defines no module"]
    assert offenders("m_test.exs", "defmodule M do\n") == ["m_test.exs: does not parse"]
  end

  test "a form the fence does not read fails, naming the file" do
    top = ~S'''
    Code.require_file("helper.exs", __DIR__)

    defmodule M do
      use Cinder.CodeHealthCase
    end
    '''

    nested = ~S'''
    defmodule M do
      use Cinder.CodeHealthCase

      defmodule Inner do
        use ExUnit.Case
      end
    end
    '''

    assert offenders("m_test.exs", top) ==
             [
               "m_test.exs: holds a top-level form other than defmodule, which this fence " <>
                 "does not read"
             ]

    assert offenders("m_test.exs", nested) ==
             ["m_test.exs: M nests a module, which this fence does not read"]
  end

  # The paths of the one `@fence_paths` attribute in `Cinder.TestPartitions`'s source, which
  # must be a list literal of strings.
  defp fence_paths(source) do
    {_ast, found} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk([], fn
        {:@, _, [{:fence_paths, _, [value]}]} = node, found -> {node, [value | found]}
        node, found -> {node, found}
      end)

    case found do
      [[_ | _] = paths] -> if Enum.all?(paths, &is_binary/1), do: paths, else: no_fence_paths!()
      _ -> no_fence_paths!()
    end
  end

  defp no_fence_paths! do
    raise "#{@partitions}: expected one @fence_paths attribute holding a list of strings"
  end

  # The test files `mix test <path>` loads for each fence path: the file itself, or each
  # `*_test.exs` under the directory.
  defp fence_files(paths) do
    paths
    |> Enum.flat_map(fn path ->
      cond do
        File.regular?(path) -> [path]
        File.dir?(path) -> Path.wildcard(Path.join(path, "**/*_test.exs"))
        true -> raise "#{path}: no such fence file or directory"
      end
    end)
    |> Enum.sort()
  end

  # One line per module of the file whose body lacks a `use Cinder.CodeHealthCase` of its own,
  # and per form the fence does not read: a top-level form other than `defmodule`, and a module
  # nested in a module's body. Only the expressions directly in a module's body count, so a
  # `use` inside a string, a test or a `quote` does not.
  defp offenders(path, source) do
    case Code.string_to_quoted(source) do
      {:ok, ast} -> ast |> exprs() |> form_offenders(path)
      {:error, _} -> ["#{path}: does not parse"]
    end
  end

  defp form_offenders([], path), do: ["#{path}: defines no module"]
  defp form_offenders(forms, path), do: Enum.flat_map(forms, &form_offender(&1, path))

  defp form_offender({:defmodule, _, [name, [do: body]]}, path) do
    body = exprs(body)

    cond do
      Enum.any?(body, &match?({:defmodule, _, _}, &1)) ->
        ["#{path}: #{Macro.to_string(name)} nests a module, which this fence does not read"]

      Enum.any?(body, &template_use?/1) ->
        []

      true ->
        ["#{path}: #{Macro.to_string(name)} does not use Cinder.CodeHealthCase"]
    end
  end

  defp form_offender(_form, path),
    do: ["#{path}: holds a top-level form other than defmodule, which this fence does not read"]

  defp exprs({:__block__, _, exprs}), do: exprs
  defp exprs(expr), do: [expr]

  defp template_use?({:use, _, [{:__aliases__, _, @template} | _]}), do: true
  defp template_use?(_expr), do: false
end
