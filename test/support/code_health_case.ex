defmodule Cinder.CodeHealthCase do
  @moduledoc """
  The case template of every fence, each test module under the fence paths of
  `Cinder.TestPartitions` (`test/code_health_test.exs` and `test/code_health/`). It tags each
  test of the module `timeout: 300_000`, and passes the module's own options, such as
  `async: true`, on to `ExUnit.Case`. ExUnit takes that tag over its 60,000 ms default and over
  a `--timeout` value. Trace mode, which `--trace` turns on and so does a `--slowest` or
  `--slowest-modules` above 0, still runs each test with no limit.

  Most fences scan the whole `lib/` or `test/` tree (`Path.wildcard`, `File.read!`,
  `Code.string_to_quoted`). ExUnit runs up to `max_cases` async fence modules at once (32 on the
  Linux host), each module's tests one after another, then the `async: false` ones. On a loaded
  host or CI runner such a scan ran past 60 s, and the fences failed on
  `ExUnit.TimeoutError` in each place a bare `mix test` or a hand fence run runs them (#2052):

  - the fence pre-run on CI run 7357, `main` at `bf7d4fca`: 22 fences, `Result: 404/426 passed`
    in 268.5 s;
  - the partitions, which run the fences again: 5 to 8 fences per run on the Linux host, and one
    on CI run 2106;
  - a hand fence run at a load average of 64 to 92: 13 fences.

  Each failure passed on `mix test.unchecked --failed` right after. 300 s is above the slowest
  whole fence run seen, CI run 7357's 268.5 s, and is the limit #2081 gave the row-cap test.

  The template's name ends in `Case`: `Cinder.CodeHealth.CompilerOptionsTest` reads a module's
  `async:` option from each `use` of a module whose name ends so. The template checks out no
  database, so `Cinder.DataCase.setup_sandbox/1`'s refusal of an async test tagged above 60 s
  does not apply. `Cinder.CodeHealth.CodeHealthCaseTest` fails on a fence module that does not
  use this template.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      @moduletag timeout: 300_000
    end
  end
end
