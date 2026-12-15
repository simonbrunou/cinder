defmodule Cinder.Indexers.Definitions.StoredTermTest do
  # The decodes of the three stored-term columns (#1841): `LoadResult.detail`, `Pin.hold` and
  # `UpdateRun.error`. Each case runs in a child VM of its own, since this VM has loaded the
  # modules whose atoms the terms hold, and a purged module leaves its atoms behind. The parent
  # encodes each term and passes the child its bytes, so the child's code names none of its
  # atoms. The child first prints which of the case's listed atom names already exist, then the
  # decoded term, or `ArgumentError` when the decode refused it.
  use ExUnit.Case, async: true

  alias Cinder.Test.ChildVM

  # The `-pa` folder of each child VM. Under `mix test --cover`, `:code.which/1` answers
  # `:cover_compiled` for a Cinder module, which `Path.dirname/1` refuses (#2195).
  @ebin Path.join(List.to_string(:code.lib_dir(:cinder)), "ebin")

  # An atom no Cinder module names: `[:safe]` still refuses it.
  @unknown :t1841_unknown_atom

  @tag :tmp_dir
  test "decode_detail/1 reads Loader and LoadCheck codes and a Loader reason", ctx do
    call = &"Cinder.Indexers.Definitions.decode_detail(#{&1})"

    assert_cases(ctx, call, [
      {[{:selector, :result_template}], ~w(result_template)},
      {[:rows_dateheaders], ~w(rows_dateheaders)},
      {:yaml_duplicate_key, ~w(yaml_duplicate_key)}
    ])
  end

  @tag :tmp_dir
  test "decode_hold/1 reads a Hold reason and a Loader or LoadCheck feature", ctx do
    call = &"Cinder.Indexers.Definitions.decode_hold(#{&1})"

    assert_cases(ctx, call, [
      {:removed_credential, ~w(removed_credential)},
      {{:not_supported, {:selector, :result_template}}, ~w(result_template)},
      {{:not_supported, :rows_dateheaders}, ~w(rows_dateheaders)}
    ])
  end

  @tag :tmp_dir
  test "UpdateRun.error/1 reads a Source, an Archive and an Updater tag", ctx do
    call =
      &"""
      Cinder.Indexers.Definitions.UpdateRun.error(
        %Cinder.Indexers.Definitions.UpdateRun{outcome: :failed, error: #{&1}}
      )
      """

    assert_cases(ctx, call, [
      {:no_master_ref, ~w(no_master_ref)},
      {:archive_corrupt, ~w(archive_corrupt)},
      {:crashed, ~w(crashed)}
    ])
  end

  # Each `{term, absent_names}` case: `absent_names` are names of the term's atoms that the child
  # must print as not existing before the decode, such as `result_template` but not
  # `not_supported`, which the child holds before its decode. The unknown atom's case comes last,
  # for each `call`.
  defp assert_cases(ctx, call, cases) do
    cases = cases ++ [{@unknown, [Atom.to_string(@unknown)]}]

    results =
      cases
      |> Enum.with_index()
      |> Task.async_stream(
        fn {{term, absent_names}, index} ->
          dir = Path.join(ctx.tmp_dir, "case#{index}")
          File.mkdir_p!(dir)
          ChildVM.run(child_code(call.(bytes_literal(term)), absent_names), dir, @ebin)
        end,
        timeout: :infinity,
        ordered: true
      )
      |> Enum.map(fn {:ok, result} -> result end)

    for {{{term, _absent_names}, {output, status}}, index} <-
          Enum.with_index(Enum.zip(cases, results)) do
      assert status == 0, output
      [existing, decoded] = String.split(output, "\n", parts: 2)
      assert existing == "existing: []", "case #{index} (#{inspect(term)}): #{output}"

      if term == @unknown do
        assert decoded =~ "ArgumentError: errors were found at the given arguments",
               "case #{index}: #{output}"

        assert decoded =~ "invalid or unsafe external representation of a term", output
      else
        assert decoded == inspect(term), "case #{index}: #{output}"
      end
    end
  end

  defp bytes_literal(term), do: inspect(:erlang.term_to_binary(term), limit: :infinity)

  defp child_code(call, absent_names) do
    """
    existing =
      Enum.filter(#{inspect(absent_names)}, fn name ->
        try do
          String.to_existing_atom(name)
          true
        rescue
          ArgumentError -> false
        end
      end)

    IO.puts("existing: " <> inspect(existing))

    try do
      IO.inspect(#{call})
    rescue
      error in ArgumentError -> IO.puts("ArgumentError: " <> Exception.message(error))
    end
    """
  end
end
