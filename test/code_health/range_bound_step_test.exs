defmodule Cinder.CodeHealth.RangeBoundStepTest do
  # A test that bounds a value with `value in floor..ceiling`, where an endpoint is computed (an
  # elapsed time's clock reads), passes values below `floor` whenever `ceiling < floor`: Elixir
  # 1.20.5 builds `first..last` with `last < first` as a range that counts down (step -1), so
  # `1004 in 2000..1004` is true. On #1717 (PR #1884) a mutant that dropped the suspension of
  # `BoundedRequestWaitTest`'s suspended wait passed this way, until a re-check found it and the
  # bound became two comparisons. Write `value in floor..ceiling//1`, whose empty range holds
  # nothing, or `value >= floor and value <= ceiling`.
  #
  # The fence reads `test/` only: its one match under `lib/`, the year bound of
  # `AnimeParser.year?/3`, has a ceiling that stays above its floor. It fails every `in` operator,
  # and every `not in`, which parses as `not` around an `in`, whose right side is a two-argument
  # `..` with an endpoint other than an integer literal (a char literal such as `?a` included, or
  # a negated one) or a module attribute. A range with a step (`a..b//s`) passes.
  #
  # Forms the walk does not follow include: `Kernel.in/2` called by name; a range bound to a
  # variable first (`r = a..b`, then `x in r`); `Range.new/2`; `Enum.member?/2` and other
  # functions that take a range.
  use Cinder.CodeHealthCase, async: true

  test "no in or not in reads a two-argument range with a computed endpoint" do
    offenders =
      for path <- Path.wildcard("test/**/*.{ex,exs}"),
          line <- path |> File.read!() |> unstepped_lines(path),
          do: "#{path}:#{line}"

    assert offenders == [],
           "These `in` checks read a range with a computed endpoint and no step, which counts " <>
             "down when the last endpoint is below the first and then holds values below the " <>
             "first. Write `x in a..b//1` or `x >= a and x <= b`:\n  " <>
             Enum.join(offenders, "\n  ")
  end

  test "the scan finds each form of the unstepped computed range" do
    source = ~S'''
    assert elapsed in floor..ceiling
    assert elapsed in @delay_ms..(stop - start)
    refute x not in 0..limit
    ok? = x in
      lo..hi
    assert String.to_integer(elapsed) in floor..(ceiling + 1)
    def f(x, lo) when x in lo..10, do: x
    '''

    assert unstepped_lines(source) == [1, 2, 3, 4, 6, 7]
  end

  test "the scan skips literal and stepped ranges, comments and strings" do
    source = ~S'''
    assert elapsed in 2_000..2_999
    assert byte in ?a..?z
    assert x in -5..-1
    assert x in @floor..@ceiling
    assert elapsed in floor..ceiling//1
    assert x not in lo..hi//1
    r = lo..hi
    # assert elapsed in floor..ceiling
    IO.puts("elapsed in floor..ceiling")
    """
    assert elapsed in floor..ceiling
    """
    '''

    assert unstepped_lines(source) == []
  end

  defp unstepped_lines(source, file \\ "nofile") do
    {_, lines} =
      source
      |> Code.string_to_quoted!(file: file)
      |> Macro.prewalk([], &{&1, unstepped_line(&1) ++ &2})

    lines |> Enum.uniq() |> Enum.sort()
  end

  defp unstepped_line({:in, meta, [_value, {:.., _, [first, last]}]}),
    do: if(fixed?(first) and fixed?(last), do: [], else: [meta[:line]])

  defp unstepped_line(_node), do: []

  defp fixed?(integer) when is_integer(integer), do: true
  defp fixed?({:-, _, [integer]}) when is_integer(integer), do: true
  defp fixed?({:@, _, [{name, _, context}]}) when is_atom(name) and is_atom(context), do: true
  defp fixed?(_endpoint), do: false
end
