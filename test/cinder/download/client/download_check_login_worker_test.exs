defmodule Cinder.Download.Client.DownloadCheckLoginWorkerTest do
  # The login sign's parser worker (#1769) through a stub `erl` in place of the real one
  # (`Cinder.Indexers.ParserWorker`'s moduledoc), as `Cinder.Indexers.ParserWorkerBoundsTest`
  # starts it. `Cinder.Test.WorkerPorts` counts the workers each call starts. The key and the
  # trace are global, so the module is not async.
  use ExUnit.Case, async: false

  alias Cinder.ConfigCase
  alias Cinder.Download.Client.Fetch
  alias Cinder.Indexers.ParserWorker
  alias Cinder.Test.WorkerPorts

  @moduletag :tmp_dir

  @origin "https://indexer.example"
  @link "https://indexer.example/getnzb/1?id=9"
  @stub Cinder.DownloadCheckLoginWorkerStub
  @plan %{rows: "input[type=password i]", fields: []}

  # The byte reader reads a password input here; the real worker finds none, since the input
  # tag ends at the comment's `>`.
  @bytes_only ~s(<html><input <!-- x --> type="password"></html>)
  # The real worker finds a password input here; the byte reader reads a comment from the
  # script's `<!--` to the end of the body.
  @parser_only ~s(<html><script>var s = "<!--";</script><input type="password"></html>)

  defp fetch(opts \\ []) do
    Fetch.bytes(
      @link,
      @origin,
      Keyword.merge(
        [
          max_bytes: 64 * 1024,
          error_tag: :nzb_fetch_status,
          plug: {Req.Test, @stub},
          resolver: fn _host -> {:ok, [{93, 184, 216, 34}]} end
        ],
        opts
      )
    )
  end

  defp from_source(page), do: Req.Test.stub(@stub, &Plug.Conn.send_resp(&1, 200, page))

  # A stub `erl` that runs `body`.
  defp stub!(tmp, body) do
    if tmp =~ ~r/[^A-Za-z0-9_\/.,-]/,
      do: raise(ArgumentError, "rename the test: sh misreads its tmp_dir #{inspect(tmp)}")

    path = Path.join(tmp, "erl")
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
    ConfigCase.put_env(:parser_worker_erl, path)
  end

  # Each failure class, the stub body that gives it, and the check's worker deadline.
  @failures [
    {:crash, "exit 3", []},
    {:timeout, "exec sleep 30", [login_deadline_ms: 2_000]},
    # Over 512 MiB of resident memory (`ParserWorker.max_memory_bytes/0`) in the same process.
    {:memory, ~S|exec awk 'BEGIN { s = sprintf("%600000000s", ""); system("sleep 30") }'|, []},
    # Over 4 MiB of answer (`ParserWorker.max_output_bytes/0`).
    {:output_too_large, "head -c 5000000 /dev/zero >&3\nexec sleep 30", []}
  ]

  for {class, body, opts} <- @failures do
    test "a worker that answers #{class} leaves the page to the byte reader", %{tmp_dir: tmp} do
      stub!(tmp, unquote(body))
      WorkerPorts.trace!()
      opts = unquote(opts)
      deadline_ms = Keyword.get(opts, :login_deadline_ms, 30_000)

      # The stub gives this class and no other.
      assert ParserWorker.run(@bytes_only, @plan, deadline_ms: deadline_ms) ==
               {:error, unquote(class)}

      assert WorkerPorts.started() == 1

      for {page, want} <- [
            {@bytes_only, {:error, :indexer_auth_failed}},
            {@parser_only, {:error, :challenge_page}}
          ] do
        from_source(page)
        assert {page, fetch(opts)} == {page, want}
        assert {page, WorkerPorts.started()} == {page, 1}
      end
    end
  end

  test "the worker deadline is 30 s without the option", %{tmp_dir: tmp} do
    # `ulimit -t` is the deadline in whole seconds plus 2 (`ParserWorker.command_args/1`).
    limit = Path.join(tmp, "cpu_seconds")
    stub!(tmp, "ulimit -t > #{limit}\nexit 3")
    from_source(@bytes_only)
    assert fetch() == {:error, :indexer_auth_failed}
    assert File.read!(limit) == "32\n"
  end

  # A worker given 0 ms is killed before the stub's first command runs, so only the port trace
  # shows that it started.
  test "a deadline of 0 or less starts no worker and reads the bytes", %{tmp_dir: tmp} do
    stub!(tmp, "exit 3")
    WorkerPorts.trace!()

    for deadline_ms <- [0, -5_000] do
      for {page, want} <- [
            {@bytes_only, {:error, :indexer_auth_failed}},
            {@parser_only, {:error, :challenge_page}}
          ] do
        from_source(page)

        assert {deadline_ms, page, fetch(login_deadline_ms: deadline_ms)} ==
                 {deadline_ms, page, want}

        assert {deadline_ms, page, WorkerPorts.started()} == {deadline_ms, page, 0}
      end
    end

    # The positive control: the same stub, with time left, starts.
    from_source(@bytes_only)
    assert fetch(login_deadline_ms: 10_000) == {:error, :indexer_auth_failed}
    assert WorkerPorts.started() == 1
  end
end
