defmodule Cinder.Indexers.Parity.ReplayTest do
  use ExUnit.Case, async: true

  alias Cinder.Indexers.Parity.Replay

  defp call(callback, args, outcome), do: %{callback: callback, args: args, outcome: outcome}

  test "outside run/2 a callback raises, and run/2 leaves no state behind, also when its function raises" do
    assert_raise ArgumentError, fn -> Replay.search("tt1") end

    assert_raise RuntimeError, fn -> Replay.run([], fn -> raise "boom" end) end
    assert_raise ArgumentError, fn -> Replay.search("tt1") end

    # A nested run restores the outer state.
    {{inner, outer}, _outcome} =
      Replay.run([call(:search, ["tt1"], {:ok, [:outer]})], fn ->
        {inner, _} =
          Replay.run([call(:search, ["tt1"], {:ok, [:inner]})], fn -> Replay.search("tt1") end)

        {inner, Replay.search("tt1")}
      end)

    assert {inner, outer} == {{:ok, [:inner]}, {:ok, [:outer]}}
  end

  test "health and fetch_download send nothing and answer :not_supported" do
    assert Replay.health() == {:error, :not_supported}
    assert Replay.fetch_download("https://x.example/a.nzb", nil, []) == {:error, :not_supported}
  end
end
