# #1665: ci.yml's `container` job runs this file's text through `bin/cinder rpc` in the booted
# release, as the image's user. It starts three parser workers, each from the release's own ERTS,
# which no other CI run reaches: the `test` job starts them from the dev shell's OTP. Two run
# `Cinder.Indexers.ParserWorker.run/3`, and one holds its page for a `.Result` round (#1903):
# `open/3`, `query/2`, `close/1`. The last line it prints is `PARSER_WORKER_CHECK:ok` only when
# `td b` answers its one row, `td:has(b[border=1])`, which ends lexbor with a segmentation fault,
# answers `{:error, :crash}`, and the held worker answers its first plan and then a round that
# reads the `i` beside each `b`. Any other result prints `PARSER_WORKER_CHECK:failed` with every
# result, and a raise makes the rpc exit 1. The job's step fails unless the rpc exits 0 and prints
# the `ok` line.
# test/cinder/indexers/parser_worker_check_script_test.exs runs this file against the real
# worker.
alias Cinder.Indexers.ParserWorker

html = "<table><tr><td><b>x</b><i>y</i></td></tr></table>"
field = %{name: "t", selector: nil, attribute: nil, remove: [], case: []}
rows = ParserWorker.run(html, %{rows: "td b", fields: [field]}, deadline_ms: 30_000)
crash = ParserWorker.run(html, %{rows: "td:has(b[border=1])", fields: []}, deadline_ms: 30_000)

held =
  case ParserWorker.open(html, %{rows: "td", fields: [%{field | selector: "b"}]},
         deadline_ms: 30_000
       ) do
    {:ok, worker, first} ->
      round = ParserWorker.query(worker, %{fields: [%{field | name: "u", selector: "i"}]})
      ParserWorker.close(worker)
      {first, round}

    error ->
      error
  end

case {rows, crash, held} do
  {{:ok, [[{"t", "x"}]]}, {:error, :crash}, {[[{"t", "x"}]], {:ok, [[{"u", "y"}]]}}} ->
    IO.puts("td b answered its row and td:has(b[border=1]) ended its worker as :crash")
    IO.puts("the held worker answered its page and one round")
    IO.puts("PARSER_WORKER_CHECK:ok")

  other ->
    IO.puts(
      "PARSER_WORKER_CHECK:failed #{inspect(other, limit: :infinity, printable_limit: :infinity)}"
    )
end
