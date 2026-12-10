defmodule Cinder.Acquisition.Indexer.Cardigann.CappedFiltersTest do
  # The capped process a grab's `jsonjoinarray` chains run in (#1878). The grab's own answer on
  # a decode past the cap is `CardigannGrabTest`'s.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Cinder.Acquisition.Indexer.Cardigann.CappedFilters

  test "answers the function's value, :killed past the heap cap, and raises, throws and exits again" do
    assert CappedFilters.run(fn -> :value end) == {:ok, :value}

    # 20 million list cells take 40 million words, past `Native.max_heap_size/0`'s 16,777,216.
    # The kill logs its heap sizes.
    capture_log(fn ->
      assert CappedFilters.run(fn -> Enum.to_list(1..20_000_000) end) == :killed
    end)

    assert_raise RuntimeError, "boom", fn -> CappedFilters.run(fn -> raise "boom" end) end
    assert catch_throw(CappedFilters.run(fn -> throw(:thrown) end)) == :thrown
    assert catch_exit(CappedFilters.run(fn -> exit(:gone) end)) == :gone
  end

  test "the capped process ends when its caller is killed" do
    test = self()

    caller =
      spawn(fn ->
        CappedFilters.run(fn ->
          send(test, {:capped, self()})
          Process.sleep(:infinity)
        end)
      end)

    assert_receive {:capped, capped}, 5_000
    ref = Process.monitor(capped)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^capped, :killed}, 5_000
  end
end
