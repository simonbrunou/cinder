defmodule Cinder.Indexers.ParserWorkerCheckScriptTest do
  # #1665: .github/scripts/parser_worker_check.exs is the expression ci.yml's `container` job
  # runs through `bin/cinder rpc` in the booted release. This test evaluates the same file in the
  # test node, against the real worker. The module is not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @check ".github/scripts/parser_worker_check.exs"

  test "prints the ok line last when the real worker answers td b and crashes on the :has()" do
    assert run_check() == [
             "td b answered its row and td:has(b[border=1]) ended its worker as :crash",
             "the held worker answered its page and one round",
             "PARSER_WORKER_CHECK:ok"
           ]
  end

  defp run_check do
    fn -> Code.eval_file(@check) end
    |> capture_io()
    |> String.split("\n", trim: true)
  end
end
