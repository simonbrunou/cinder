defmodule Cinder.Download.PollerSkeletonTest do
  use ExUnit.Case, async: true

  test "pass_log: needs the stateless flavour and a first_interval:" do
    for opts <- [
          "stateful: false, pass_log: Cinder.Subtitles.SweepRun",
          "first_interval: 1, pass_log: Cinder.Subtitles.SweepRun"
        ] do
      source = """
      defmodule Cinder.Download.PollerSkeletonTest.BadPassLog do
        @default_interval 1_000
        use Cinder.Download.PollerSkeleton, log_prefix: "bad", #{opts}
      end
      """

      assert_raise ArgumentError, "pass_log: needs stateful: false and a first_interval:", fn ->
        Code.compile_string(source)
      end
    end
  end
end
