# Testing

## When a test is owed

A run of the app proves a feature or a fix. A test stays in the suite only where no later run
would show the break. The maintainer asked for this on 2026-12-07 ("Testing a feature should be a
run on a sandbox"), and PR #2145 cut the suite from 12,373 tests to about 6,300.

- Prove the change with a run of the app on the branch's last commit: each step of the PR's test
  path and each acceptance criterion of the issue, with what each step showed in the PR body. One
  run can cover several criteria. [code-navigation.md](code-navigation.md) "Tidewave: the running
  dev app" says how to serve the dev app, and names the scripts that run it with a fake indexer
  source or against a local indexer listener.
- Where the dev app cannot reach the path, such as a download client's answer, a wedged mount, a
  race or a deadline, a throwaway test is the run. Write it, run it with `mix test.unchecked`
  and quote its result in the PR body ("Running tests" below). Then delete it, unless the path
  is in a kept class below and no kept test covers it: then it stays as that class's test.
- A change the app does not run is proven by a read or a run of its own: the read or run that
  [workflow.md](workflow.md) "Tool claims" asks of a sentence in a doc or a comment, the harness
  run that [ci.md](ci.md) "Changing a workflow" asks of a `run:` step with logic of its own, and
  a run of the script itself, or of a test that uses the helper, for a script or a test helper.
- A bug fix starts with a run that shows the bug, through the app or a throwaway test, and ends
  with the same run showing it gone.
- A test stays in the suite only for a **kept class**. In classes 1 to 7, a later change can
  break the behaviour while no one runs that path again, and the break costs data, access, a
  secret, a wrong grab or a worker that hangs or crashes.
  1. **Access.** Sign-in, sessions, roles, the approval gate and `/api/v1` keys. An event or an
     API action that only an admin may run. Data that only its owner may read, such as the
     export.
  2. **Files.** A write or a delete under a library root or a download folder, a removal Cinder
     asks a download client to make, a staged import and a sidecar swap.
  3. **Secrets.** A secret stays out of a log, a page, LiveView assigns and an export, out of a
     request to a host other than its credential host, and out of the parser worker's input.
  4. **Stored data.** A migration that rewrites rows, or that rebuilds a table holding triggers
     or foreign keys, run on a database that holds rows.
  5. **Picks.** A table whose rows are the spec: the release-name parsers and scorers, the
     language rules, the title guard, the file-to-episode mapping and the upgrade rule. A wrong
     pick found on prod adds its row.
  6. **Untrusted input.** A reader of bytes that an indexer, a definition or an archive supplies
     returns its error instead of raising, and stops at its size cap.
  7. **Bounds and recovery.** A retry cap or a deadline that ends a failing download or request,
     a rollback that undoes a refused write, and the recovery of a poller or an import after a
     crash. One test per bound or recovery path.
  8. **Fences.** `test/code_health_test.exs` and the files under `test/code_health/`, each a scan
     of the sources for a production rule.
- A change outside the kept classes adds no test. That covers a page's layout or copy, a log
  line's wording, a path the run already showed, a test helper, a script, a CI step, a doc and a
  comment. A kept class wins where both apply: a helper that decides whether a path is safe to
  write is class 2.
- Before you add a test, look for a kept test of the same behaviour and give it one more row or
  assertion. The PR body names each added test with its kept class and the break that turns it
  red.
- A new or changed test of a refusal, a guard or a redaction gets one red control before review:
  break the code it guards and watch the test go red, with `scripts/mutation-check` or by hand. A
  bug's own red run counts.
- When a change turns a test red, the PR either meant to change the behaviour that test asserts
  or it did not. When it did, and the issue or the PR body names that change, update the test in
  a kept class, delete it outside one, and list each deleted test in the PR body. When it did
  not, the code has a bug: fix the code.
- A review finding that says only that a case has no test counts when the case is in a kept
  class and no kept test goes red on its break. Outside the kept classes, answer it with the run
  that shows the case working, added to the PR's test path.
- An incident, such as a review round or a red run, goes in the PR body or the issue, and adds
  no bullet to this file. A new trap bullet, a change to this section and a new fence are the
  maintainer's call: file an issue labelled `ready-for-human` that proposes the text, and make
  the change only in a thread whose issue holds the maintainer's decision for it. A sentence of
  this file that the code has made false is corrected or cut without one.
- A task is done when its run or read is in the PR body and `mix test` is green, or the fence run
  on a docs-only branch ("Running tests" below).

## Running tests

- The fence run is the alias's compile, format and Credo gates with the repo-wide fences:
  `mix test test/code_health_test.exs test/code_health`. Before a branch's first full `mix test`,
  do the fence run with each test file the branch added or changed appended. A bare `mix test`
  runs the fences first too (AGENTS.md "Commands"), but it runs the branch's own test files
  only in its partitions. Each fence module, a new one included, uses `Cinder.CodeHealthCase`
  in place of `ExUnit.Case`, whose `timeout: 300_000` tag ExUnit takes over its 60 s default
  and over `--timeout` (#2052).
- A docs-only branch does the fence run before its first push, in place of a full `mix test`. Each
  file it changes fits the first case of the review-fix bullet below; despite the term, that case
  also takes in scripts, workflows and `.agents/skills/` files. Append the test files that case
  adds for each changed file. CI's full run on the PR's pushed SHA then meets a done-when that
  asks for `mix test`, and `scripts/merge-pr` merges only once that run is green. A review fix
  commit or a merge of `origin/main` that leaves the branch docs-only takes the same fence run
  before its push. A changed file outside that case, or one that case sends to the fourth case,
  makes the branch owe its first full `mix test` before its next push. The maintainer decided
  this on #1469.
- A full `mix test` ends with its slowest partition, and the dev host's load lengthens it. On
  #1473, at a load average of 11 to 24 on its 16 CPUs, a 4-partition run of `mix test.unchecked`
  took 375 s, without the gates and before #1498 split its slowest module. On #1503 two full runs,
  gates included, started at a load of 61 and 64 and took 625 s and 755 s. Once its fences pass, a
  partitioned run also waits, for up to 60 minutes, while another partitioned run on the host holds
  the host-wide lock (`Cinder.TestPartitions.HostLock`), and prints this line:
  `mix test: waiting for the full run of <checkout>, which holds the host-wide lock <path>`. It
  prints `waiting for another full run` when the lock file names no checkout. Full runs side by
  side at a load of 80 to 114 had failed 7 to 30 tests each that the branch did not touch (#1986).
  The wait and the run each pass the 600 s cap of one foreground Bash call, so start a full run in
  Claude Code with `run_in_background` and `timeout: 7200000`, the Bash tool's maximum. A
  background call stops at its `timeout`: on #913 a run cut off at 600000 cost about 20 minutes to
  the green rerun. At load 61 and 64 the two #1503 runs also failed seven tests the branch did not
  touch, on time limits and lost database connections, and each passed when run again outside the
  full suite (#1456, #1510 to #1512). After a full run that failed tests,
  `mix test.unchecked --failed` runs only those tests again; [ci.md](ci.md) "Flake" says when a
  failure counts as a flake. To diagnose a flake that only full runs have shown, loop the failing
  file with `mix test.unchecked --repeat-until-failure <count> <file>` beside the contention you
  suspect (a logger flood or log captures turned on and off from a throwaway test, a CPU hog), with
  a probe that prints the awaited message's latency. More full runs make no loop: on #1463 a
  one-process and a partitioned run took 18 and 10 minutes at a load of 20 to 65 and never repeated
  the failure.
- While a full `mix test` runs, keep every mutation check, probe and throwaway edit in another
  worktree, or wait for the run to exit. The run reads the checkout until it exits: its fences
  scan the sources, and each partition runs `mix test.unchecked` in that checkout with only the
  build folder copied (`Cinder.TestPartitions`). On #1819 (PR #2062), a `Process.sleep(30_200)`
  probe written into a stub in `indexer_test.exs` during the branch's full run failed a fence of
  that run. The second full run then waited for another checkout's lock and ended about 20
  minutes after it started.
- Once a full `mix test` passed on the branch, a review fix commit takes a short run before its
  push, never a second full suite: the fence run with the test files the four cases below add for
  each file it changes. CI runs the full suite on the push, which runs every file these short
  runs skip, and the PR merges only once that run is green (AGENTS.md "Merge authority"). The
  maintainer decided this for every thread on #1553. On #905, #945 and #873, another full run on
  such a fix took 4 to 5.5 minutes of the CPU the host's agent threads share, and on #903 three
  took about 20 minutes. On #942, #986 and #1193, full runs after a fix to `.agents/skills/`
  Markdown, a `docs/adr/` file or `ci.yml` cost each thread about 7 minutes, though no test
  outside the fence run reads those files.
  - A file that the suite neither compiles nor loads: one outside `lib/`, `test/`, `config/`,
    `priv/` and `deps/` that is not `mix.exs` or `mix.lock`, and not under `docs/audits/` (the
    fourth case). Add each test file that reads it. A test can read a file via a directory above
    it, so search for the file's path and for each directory above it:
    `rg -l -F -e docs/adr/0001-x.md -e docs/adr -e docs test`. A listed file that the fence run
    runs (`test/code_health_test.exs`, `test/code_health/`) needs no reading. Read the hits of each
    other listed file with `rg -n`, and add that file when a hit hands the changed file's path, or
    a directory or glob that holds it, to code that reads, lists, stats or runs files:
    `bounded_command_lookup_test.exs` looks up `scripts/seed-worktree` as an executable. A hit in
    prose (a comment, doc text, a message, a test name, a URL), a path to another file, a path
    under a temporary root or a map key adds nothing. When you cannot tell, add the file. A hit in
    a `test/support/` file that reads the changed file sends it to the fourth case, since any test
    that uses that file can read it. The search misses a root glob (`"*.exs"` in
    `invisible_characters_test.exs`), a glob that splits a directory name
    (`.{forgejo,github}/workflows/*.{yml,yaml}` in `beam_version_pins_test.exs`) and a read through
    `lib/` (`Cinder.Changelog.check(".")` in `code_health_test.exs`). Only fences read that way
    today, and the fence run runs them.
  - Ordinary `#` comments in `.ex` and `.exs` files, and `@doc` and `@moduledoc` text in `.ex`
    files of modules no `doctest` names. When a comment or doc text under `lib/` changed, add
    every file that `rg -l '"lib/' test` lists: some of them scan `lib/` with patterns that a
    comment or doc text can match.
  - `_test.exs` files. Add each changed test file that still exists, and every file that
    `rg -l <path> test -g '*_test.exs'` lists for each changed path and for a renamed file's old
    path (`git diff --name-status -M HEAD^` shows both once the fix is committed). A test file can
    break another one through shared state, such as an `async:` flag or a config key it no longer
    restores. On #1123, four full runs after test-only fixes took 21 minutes, and one on #1127 took
    7 minutes.
  - Any other file, such as code under `lib/`, `config/` or `priv/`, `mix.exs`, `mix.lock`, a
    `test/support/` file, a file that a `test/support/` file reads, or the doc text of a module
    that a `doctest` names. Add each test file that `rg -l` lists under `test` for the changed
    module, function, config key or file name. A module aliased in a `{...}` group shows only its
    last name segment, so search that segment too. A `test/support/` file the search lists adds
    each test file that names its module. Add every file that `rg -l '"lib/' test` lists for a
    change under `lib/`, `test/cinder/books_b0_contract_test.exs` for a file under `docs/audits/`,
    and each file `rg -l -F priv/gettext test` lists for a gettext catalog. For each changed string
    literal or msgstr, add each file that `rg -l -F` lists under `test` for its old and its new
    text: a test can assert a label through a list that names neither the module nor the file. When
    you cannot tell, add the file.
- A merge of `origin/main` (AGENTS.md "Merge authority") into a branch that is not docs-only runs
  the full `mix test` before its push: the cases above pick tests from a fix commit's own files,
  not from the commits `main` brings in. A release runs it too ([workflow.md](workflow.md)
  "Releasing" step 2). A merge made only to clear a `dependency-audit` red or a `container`
  Trivy red that a fix on `main` clears ([ci.md](ci.md) "New advisory"), on a branch whose
  full `mix test` passed and with no conflict, takes a review fix commit's short run instead:
  the fence run with the test files the four cases above add for each file the merge brings in
  (`git diff --name-only HEAD...origin/main`, run before the merge), and each test file the
  branch added or changed. The cases then pick tests from what `main` brings in, and CI's full
  run on the push is the gate, as the maintainer decided on #1553 for a review fix commit.
  PR #1565 kept the full run for every merge, since the first comment on #1553 has a merge
  keep the run the repo's docs ask for; this narrows that choice. On #1510 (PR #1576) and #1581
  (PR #1592) a full run after such a merge took about 7 and 10 minutes.
- Run a red run, a mutation check or a throwaway test with `mix test.unchecked`, which takes the
  same arguments as `mix test` (`<file>:<line>`, `--failed`, `--only`, `--seed`). It creates and
  migrates the test database, then runs ExUnit in one process, never in the partitions a bare
  `mix test` starts (AGENTS.md "Commands"), and without the `mix test` alias's gates: compile
  warnings, the format check, `credo --strict` and test-file warnings. A mutant that leaves a
  variable or helper unused, trips the type checker or nests too deep for Credo still reaches
  the `Result:` line. Compiler warnings still print, and a failing test still exits non-zero.
  The format check and Credo do not run at all, so `mix test` stays the only "done" gate. On
  #1149 those gates stopped 6 of 14 mutants before ExUnit, about 13 minutes of rewrites, and
  #851 records 22 more threads that lost runs to them. Both aliases stop before ExUnit with
  `mix test: no such test path: <path>` when a path under `test/` names no file or directory.
  Mix itself fails only when none of the given paths matches: on #786 a fence run with one
  mistyped file exited 0 without running it. A `<file>:<line>` can select a neighbour of the
  test you meant, as a bullet below says. Make a mutation's, probe's or throwaway test's edit in
  a checkout whose full `mix test` has exited, as the bullet above that starts "While a full
  `mix test` runs" says.
- A throwaway test runs with `mix test.unchecked`. Before you edit an existing test file, copy it
  outside `test/` and restore it after the run. Delete a new file, unless it stays as "When a test
  is owed" says. Report from the test body with
  `flunk(inspect(value, limit: :infinity, printable_limit: :infinity))`, since `inspect/1` cuts
  long lists and strings.
- Run the branch's new tests, or a throwaway test, against the merge base's code with
  `scripts/test-at-base <merge base> <lib file>... -- <mix test.unchecked argument>...`: the red
  run before a fix, and the runs that prove a changelog sentence about what Cinder did before it.
  It puts each named file back as the merge base holds it and restores it afterwards, also on a
  signal. Its header gives the lib files to name and the exit codes. On #788 and #1322 the swap
  and the restore were done by hand: about 6 minutes on #788, and three hand swaps on #1322.
- Run a list of one-edit mutants with `scripts/mutation-check <file> <mutants.json> <test>...`. Its
  header gives the JSON shape, the checks it makes before the first mutant runs, the verdicts and
  the exit codes. Read the lines it prints under each verdict: the lines the edit removed and
  added, then the failed tests of a kill, each with its message, up to 10 lines, and the `code:`
  lines ExUnit prints, or the errors of a run with no result. A kill's lines come from the failure
  record that `Cinder.MutationFailures` writes, so a line a passing test prints never reaches them
  (#1532). A test that runs another `mix test` adds that run's failures to the record. On #702 a
  hand-written loop chained `diff && run_suite` and ran no mutant, and #1230, #1250 and
  #1254 each wrote a loop by hand.
- Select each test a mutant must kill by name: after the test file, give one
  `--only "test:test <name>"` per test. `<name>` is what a `--trace` run prints after `* test `:
  the test's name, prefixed by its `describe` block's name and a space when it sits in one. Put
  a `\` before each `$`, backtick or `"` in the name. A mistyped name among several drops its
  test, so `scripts/mutation-check` exits 2 when the control passes fewer tests than it has
  names. When no name matches, the control ends on `Result: 0 tests` and the script exits 2. The
  script also runs nothing and exits 2 on a `<file>:<line>` that starts no test or `describe`.
- A `<file>:<line>` runs the closest test that starts at or above that line, or the whole
  `describe` when the line is the `describe` line itself. A line above the test's own, such
  as the blank line before it, or one that an edit above the test shifted, runs a neighbour.
  `scripts/mutation-check` refuses a line that starts no test or `describe`, but a shifted
  line that lands on another test's first line still tests that test. A line above a file's
  first test, other than a `describe` line, runs no test, and `mix test.unchecked` exits 0 on
  `Result: 0 tests`. On #1479 (for #1460) `requests_test.exs:129` named the blank line above
  that PR's new test at line 130. `--dry-run` on `6a5cd9ea` shows that line selects the test
  at line 114, and #1502 records three mutation runs there that checked the wrong test. Before
  a direct `mix test.unchecked <file>:<line>` run, check that `--dry-run` lists the test's own line.
- Ecto applies each migration version to a test database once. `mix test` and
  `mix test.unchecked` migrate their database first and record each version they run, so a later
  edit to that migration never runs there. Write the body of a migration that
  `mix ecto.gen.migration` creates before the next test run: on #1645 the empty `change/0` ran
  first, and the tests that read `blocked_releases` then failed with
  `no such column: b0.indexer_source`. After any edit to a migration a test run already applied,
  drop each test database and let the next run migrate it afresh: `MIX_ENV=test mix ecto.drop`
  drops `cinder_test.db`, and `MIX_TEST_PARTITION=<n> MIX_ENV=test mix ecto.drop` drops
  `cinder_test<n>.db`, for each `<n>` that `ls cinder_test*.db` lists.
- A boot-time DB read from any process but `Cinder.Supervisor` stalls every `mix test` until the
  pool drops it: 60 to 90 s at the test env's `queue_target` (#1018). When you add a read at
  boot, gate it off in `config/test.exs`, as `warn_unprotected_at_boot` does. When you change
  `Cinder.Repo`'s test pool options, time the boot before and after. The cause:
  `Cinder.Settings.start_link/1` reads the DB inside the supervisor, and the Sandbox boots in
  `:auto` mode, so the supervisor owns the one connection until `test_helper.exs` switches to
  `:manual`. On the dev host, `MIX_ENV=test mix run -e ':ok'` boots in about a second, and a
  one-file `mix test` takes about 12 s, 10 of them Credo. A one-file run past 20 s whose ExUnit
  run takes under a second points at such a stall.
- A new UI string fails `translations_complete_test` until you run
  `MIX_ENV=test mix gettext.extract --merge` and write its French msgstr in
  `priv/gettext/fr/LC_MESSAGES/default.po`. When an existing msgid is close enough, the merge
  fills the new one with that translation and flags it `#, fuzzy`. Remove the flag and rewrite
  that msgstr by hand, especially when the new msgid contains an old one: "Jellyfin web URL"
  was filled with "URL Jellyfin", the translation of "Jellyfin URL". For more than a few new
  msgids, write each with its French msgstr into a scratch `.po` and fill the catalog from it with
  `scripts/gettext-fill.exs` ([workflow.md](workflow.md) "Merge conflicts" has the command),
  which also clears the `#, fuzzy` flag on the entries it fills. The merge also flags `#, fuzzy`
  a reworded msgid close to an old one in `priv/gettext/en/LC_MESSAGES/default.po`. Leave that
  flag: every English msgstr is empty, and Gettext compiles no clause for an empty msgstr
  (`deps/gettext/lib/gettext/compiler.ex`), so the page shows the msgid. On #912 a re-check
  flagged three of them and clearing them forced a full `mix test` for a catalog change, about
  10 minutes; #948 regenerated four.
- To show the request an adapter sends outside the suite, for a PR's test path, run a script with
  `MIX_ENV=test mix run --no-start` against a local listener that logs each request line, such as
  Python's `http.server`. `--no-start` starts neither Cinder nor its dependencies, so the script
  first runs `Application.ensure_all_started(:req)`, then starts `Cinder.HTTPPolicy.TaskSupervisor`
  with `Task.Supervisor.start_link/1`, since `HTTPPolicy.bounded_request/2` runs each request under
  it. It points the config key the adapter reads at the listener with `Application.put_env/3`,
  whose new list drops any `req_options` plug `config/test.exs` sets there. It calls the adapter
  module itself, since `config/test.exs` points each external-service behaviour at a Mox mock,
  except `Cinder.Acquisition.Indexer`, whose adapters send their requests to a `Req.Test` stub. On
  #1627 (PR #1701) the first run exited on the missing supervisor, and the first draft of this
  bullet left out `:req`. For a Newznab or Torznab search through `IndexerSource.Native`, run
  `scripts/dev-native-search.exs` instead: it serves its own listener and prints each request
  line ([code-navigation.md](code-navigation.md)).
- To read what .NET answers for a Cardigann engine rule that copies Prowlarr's behaviour, such as a
  regex, a date format or the replacement syntax, run `dotnet fsi`. The header comment of
  `test/cinder/acquisition/indexer/cardigann/dotnet_date_test.exs` shows how a test records the
  .NET call, its options and the SDK version beside the rows that came from it. From the checkout,
  `nix build --no-link --print-out-paths --inputs-from . nixpkgs#dotnet-sdk_8` prints the path of
  the SDK the repo's flake lock pins. Run `<path>/bin/dotnet fsi <script>.fsx` with `TZ=UTC`,
  `DOTNET_CLI_TELEMETRY_OPTOUT=1`, `DOTNET_NOLOGO=1` and `HOME=<scratch dir>`, and keep the script
  and its output in that scratch directory. `TZ=UTC` makes .NET's local zone the engine's UTC. The
  two `DOTNET_` variables keep the welcome banner, the telemetry notice and the certificate notice
  out of the output, and `HOME` keeps the SDK's first-run files, an HTTPS development certificate
  among them, out of your home directory. The first run in a new scratch home prints
  `An issue was encountered verifying workloads` on stdout, which changes no result.

## Traps in the tests that stay

Read the group that matches the test you write or change. Each bullet says how a test of that
kind passes on broken code or fails on correct code.

### Negative assertions and tables

- Pair a refute on a collection with a positive control that proves the collection is the right
  one and populated, and refute the stem, not a guessed inflection. After a rename that changes
  how an identifier is built, run the red control again on every negative that names it.
- When two guards stop the same effect, the mutant that breaks one survives the other. The
  negative test then also refutes what only the other guard leaves, such as the value it returns
  or a log line it writes. On #1659 (PR #1785), `IndexerStatus.record/3` drops the answer of a
  grab whose configured indexer was deleted during the fetch, and the foreign key would refuse
  the insert anyway. The mutant that skipped the drop survived until the test also refuted the
  `not recorded` warning that the refused insert logs.
- A table of negative cases gives each case one control case per input the rule reads, each
  keeping everything but that input, so no case passes on another failure. Read those inputs off
  the rule the guard enforces, not off the guard's code. A guard that reads too little passes
  a control built from what it reads. On #1671 (PR #1836) four cases put
  `{{ if .Config.passkey }}…{{ end }}` in a magnet field. `Template` refuses an `if` with no
  `else`, so each row was dropped on that error, not by the secret-link guard. Three of their
  mutants survived, and with the guard switched off each case still showed no row. The fix gave
  each case a control with `.Keywords` in place of the secret (`@names_keywords` and
  `@names_keywords_blank`), which a template the engine refuses turns red. On #1672 (PR #1858)
  the rule says a secret goes only to a credential host. A fix refused a redirect whose
  `Location` is not UTF-8 while the indexer held a secret, whatever its host. Its one control,
  the same redirect from an indexer with no secret, passed. The rule also reads the host. A
  re-check found a non-UTF-8 redirect to the indexer's own host refused, on the grab and on the
  search. A fix commit and a hunk check followed.
- A negative test of code that rescues every raise, such as `Subtitles.fetch_missing/3` (its
  `fetch_one/6`) or a poller's `poll/1` (`isolate/2` in `Cinder.Download.PollerSkeleton`), stubs
  the action to succeed and to send the test process a message, then runs `refute_received` on
  that message once the synchronous call returns. A `deny/3`, an unstubbed mock or a stub that
  calls `flunk` raises inside that rescue, so the test stays green when the code acted. A poller
  runs its units in its own process, where `self()` is the poller. Make the stub reach that
  process, bind `test_pid = self()` in the test body and `send(test_pid, ...)` from the stub, as
  `Cinder.Download.TvUpgradeArbitrationTest` does with `setup :set_mox_global` and
  `watch_grabs/0`. `poll/1` is a `GenServer.call` that replies after the units run, so the
  message is in the test's mailbox when it returns, unless a unit hands the work to another
  process without waiting for it. An entry point that only enqueues, such as
  `Subtitles.fetch_after_import/4`, returns before the work runs. On #1412 (PR #1423), a `deny/3`
  on the subtitle download survived the mutant that let the download run, and the reporting stub
  killed it.
- A table test built with `for` whose answers can be `false` or `nil` binds each row's whole
  cell and filters on it: `cell = {input, f(input)}, cell != {input, expected}`. A bare
  `answer = f(input)` clause is itself a filter, so every row whose answer is `false` or `nil`
  drops out unchecked. On #1415 (PR #1436) the `sidecar?/2` table bound only the answer. One
  mutant compared all of wanted `pt-br` with a name's language, so it refused `M.pt.srt`. That
  row dropped out, the mutant survived `scripts/mutation-check`, and it took a test rewrite and
  a second mutation run.
- A test of a limit (a lifetime, a rate-limit window, a cap) pins the value the app runs with,
  without waiting it out: `PasskeyChallengesTest` "an entry lives 3
  minutes by default" asserts the stored expiry, and `IpRateLimiterTest` "the :passkey_options
  window lasts one minute from its first request" moves the window's start to 59 s and 60.001 s
  ago. The expected value is a literal in the test. A test that shrinks the limit with `put_env`,
  or takes its expected value from the module it tests, passes at any value. On #1568 every
  expiry test set `:passkey_challenge_ttl_ms`, no test reached the end of the `:passkey_options`
  window, and the cap test filled the store to `max = PasskeyChallenges.max_entries()`. Mutants
  that set the TTL and the window to a day and the cap to ten times its value survived until the
  Spec review, and closing them took a test per limit.
- A reader of untrusted input, such as a Cardigann definition (ADR 0005), returns its error on
  a malformed value and never raises. Its tests fill every slot of one fixture, then put each
  wrong shape in each slot in turn (null, a scalar, a list holding a scalar, a list holding null,
  an empty mapping, a mapping holding null, a list holding an empty mapping) and assert that
  no call raises. `test/cinder/indexers/definitions/loader_test.exs` "load/1 raises on none of
  seven value shapes in any slot" is the model. It runs its loads through `Task.async_stream`
  in 1.6 s on a quiet host and 2 to 4 s at a load of 61, where a first draft with nine shapes,
  one load after another, took 19 s. It passes `timeout: :infinity` to `Task.async_stream/3`,
  since the default 5 s per task failed `LoadCheckTest`'s copy of the sweep once in a full
  `mix test` on a loaded host (#1806). Each sweep carries `@tag timeout: 300_000`, since a starved
  CI runner stretched this one past ExUnit's 60 s default while it was still starting loads (#2068).
  A hung load still fails the test at 300 s, outside trace mode. `--trace` turns trace mode on, and
  so does a `--slowest` or `--slowest-modules` above 0. On #1664 the Standards review found that
  `[~]` in two list slots raised `BadMapError`, a fix round the sweep would have saved. A commit
  that adds a check over the loaded copy, such as one that adds a
  `Cinder.Indexers.Definitions.LoadCheck` code, or makes a check read another slot, adds or extends
  a sweep that runs that check over every slot it reads. Each fixture reads no code before the
  sweep: a check that stops at its first refusal reads no slot after it, and an empty list shows
  that none stopped. A slot supported under only one response type therefore gets a fixture of its
  own (`rows.count` is supported only on an all-JSON search). On #1678 the Standards review found
  the JSON, XML and certificate checks outside any sweep, and the sweep then found
  `certificates: [null]` raising in `Regex.match?/2`.

### LiveView and client JS

- A LiveView test asserts on an element, never on the whole view's HTML
  (`deps/phoenix/usage-rules/liveview.md`): `has_element?(view, selector, text)` or
  `view |> element(selector, text) |> has_element?()`. An `assert render(view) =~ text` passes on
  that text anywhere in the view, such as a flash or another season's panel, so it stays green
  once the element under test is gone (#1248). The whole view's HTML is what `render/1` and
  `render_async/1,2` return for a view, the `html` of `{:ok, view, html}` from `live`,
  `live_isolated` or `follow_redirect`, and what every event render returns: `render_click/2`
  and the others answer with the whole view even when given an element. Three forms stay
  allowed. A `refute` on the whole view, since absence anywhere is the stronger claim, and the
  settings tests use it to show a secret is never echoed. An assert on `render(element(...))` or
  `render_async(element(...))`, which return only that element's HTML. An assert on a
  function-component render (`render_component/2`, `rendered_to_string/1`) or a controller
  response (`html_response/2`, `conn.resp_body`), which has no view for `has_element?/3` to
  query.
- A test that sends a LiveView a message with `send(view.pid, msg)`, where the view's
  `handle_info/2` passes it on to a component with `send_update/3`, calls `render(view)` once
  before the call that checks the component. Each `render/1` or `has_element?` call pings the view,
  then reads the HTML the view has sent back. `send_update/3` sends the update to the view's own
  pid, so it can queue behind the first call's ping. When it does, and its HTML reaches the test
  after that call reads, the call sees the component as it was before the message. A `refute`
  there then passes on the unfixed code. The second call's ping queues behind the update. Each
  further message on the way, such as a `send(self(), ...)` before the `send_update/3` or a
  `send_update/3` from the component's `update/2`, takes one more `render(view)`. No count of
  calls waits for `send_update_after/4`: poll a positive assert until it holds, as `eventually/2`
  in `CinderWeb.SettingsIndexersTest` does, before the `refute`. On #1660 (PR #1797) the red
  run of "a reset names no Test that still runs" in that module passed while its `refute` was
  the first call after the send. On that page a probe's first call found the reset's notice in
  0 of 20 runs, and its second call in 20 of 20.
- A test that fires an event, such as `render_submit` or `render_click`, whose handler passes
  work on with `send_update/3` or `send(self(), ...)`, counts its `render(view)` calls as the
  bullet above does: one for each message the view sends itself while it handles an earlier
  queued message. The handler's own messages queue before its reply reaches the test, so they
  take none. A `send(self(), ...)` from the component's `update/2` takes one. Count them before
  the test's next database write too, since the view can read the database after that write. On
  #2014 (PR #2027) `SetupLive`'s `validate` sent the indexers table a refresh, whose `update/2`
  sent the page `:indexers_changed`, and the page recomputed its Finish gate on it. A
  `has_element?` right after the submit could be answered before that message, and on a loaded
  host the gate then read the indexer the test disabled next. With a `Native` clock stub that
  slowed the refresh by 300 ms in the page process, the test failed with no `render(view)` before
  the check and passed with one.
- `render_change` and `render_submit`, given a view and an event or given an element, send their
  value through `Plug.Conn.Query.encode/1`, which leaves out an empty map or an empty list
  (`deps/phoenix_live_view/lib/phoenix_live_view/test/client_proxy.ex`):
  `%{"indexer" => %{}, "secrets" => %{"api_key" => "x"}}` encodes as `secrets[api_key]=x`, so
  the handler gets no `"indexer"` key. A test of a payload holding an empty map gives that map a
  key the handler ignores, such as `%{"indexer" => %{"other" => "x"}}`. On #1661 (PR #1814) a
  forged-payload test's save never reached the handler that matched both maps, and a debug round
  found why.
- A client JS hook's logic that stubs can drive (its pushes and their replies or failures, a
  rejoin, the browser dialog) lives in its own module, such as `assets/js/passkeys.js`. A Node
  test of such a module, where "When a test is owed" keeps one, goes in
  `test/js/<module>_test.mjs`. `mix test` runs each such file through
  `test/cinder_web/js_hooks_test.exs`; run one alone with `node --test <file>` in the dev shell.
  Behaviour that needs a real page (a patch, focus, a WebAuthn ceremony) runs in a browser script
  under `.github/scripts/`, which `mix test` does not run: [ci.md](ci.md) "Browser scripts
  locally" says how to run one.

### Config, mocks and shared processes

- Tests never hit the network or a real service. `config/test.exs` points each external-service
  behaviour at its Mox mock, so a test that needs service behaviour sets an expectation on the
  mock. The behaviour list is in [architecture.md](architecture.md). `Cinder.Acquisition.Indexer`
  is the exception: the test env keeps the `:indexer_adapters` map of `config/config.exs`, the
  real Newznab, Torznab and Cardigann adapters. Newznab and Torznab requests go to the
  `Cinder.NewznabStub` `Req.Test` plug, which `Cinder.NewznabFixtures.route/1` stubs. Cardigann
  requests go to `Cinder.CardigannStub`, which `Cinder.CardigannFixtures.route/1` stubs, through
  the resolver `config/test.exs` sets, which answers by the host name's ending. A test that needs
  another map sets it for its run with `Cinder.ConfigCase.put_env/2`.
- A test sets a `:cinder` env key with `Cinder.ConfigCase.put_env/2`, which restores the old value
  on exit; `put_env/1` takes a keyword list of keys. For keys the test changes another way (a
  settings save, `Application.delete_env/2`, a raw write such as a filesystem barrier),
  `Cinder.ConfigCase.restore_env_on_exit/1` restores them by the same rule: a key unset before
  is unset after, and a set key, `nil` included, gets its old value back. For a keyword-list key,
  `Cinder.ConfigCase.put_config/2` merges the overrides and restores the same way. The household
  size band (`:tv_min_size`, `:tv_max_size`, read by `Cinder.Acquisition.HouseholdPolicy.band/1`)
  is one such key. When other test modules also read the key, as several read the band, set it
  from an `async: false` module.
- `config/test.exs` selects `Cinder.Acquisition.IndexerMock` as the indexer source, so a grab's
  recorded source, `prowlarr` or `native`, is never the selected one. When a fetch through the
  recorded source fails with an error outside `Download.permanent_submission_errors/0`,
  `Cinder.Download.GrabFailure.guard_fetch/2` answers `{:error, :indexer_changed}` in its place,
  the client returns that, and `Cinder.Download` drops the grab with no retry. The `GrabFailure`
  moduledoc says what each kind does next. A test that makes such a fetch fail and checks
  anything but that drop (the error the client got, a retry, a strike, a search attempt, a held
  book's reason) first selects the recorded source with
  `Cinder.ConfigCase.put_env(:indexer_source, IndexerSource.Prowlarr)`, or `IndexerSource.Native`.
  On #1656 the user-info Prowlarr case of `intent_test.exs` lost its retry this way until it
  selected Prowlarr.
- A test that checks what a function was called with or returned (the opts a judge got, the
  bytes `:zlib.safeInflate/2` gave back) reads them from `Cinder.CallTrace.calls/2`, whose
  moduledoc lists the traps of a hand-written `:erlang.trace`. On #1646 a hand-written trace
  failed twice: it got no message for the test process's own calls, then its pattern matched no
  function in a module that was not loaded yet.
- A test that saves settings (`Cinder.Settings.save/2`, or `put/2`, `delete/1` and `save_form/1`,
  which go through it) runs in an `async: false` module that restores every
  `Cinder.Settings.env_keys/0` key, as `Cinder.SettingsTest` does. Each save rebuilds those keys
  from the stored rows, so a `put_env/2` or `put_config/2` value on one of them is gone once the
  save returns. A key with no row falls back to the boot capture (`Cinder.Settings.Overlay.base/1`)
  only where its overlay writer reads it, such as a module's config (Prowlarr's) and a definition
  with `bootstrap: :base`. On any other key, and on `:indexer_source`, whose writer keeps a
  captured module only when no option lists it, seed a stored row instead. On #1662 (PR #1828) a
  `put_config/2` of Prowlarr's `base_url: nil` before a save left the test green even with the
  saved `prowlarr_url` row dropped from that save. Seed the starting state as rows with the raw
  `save/2`, which also stores a value `save_form/1` refuses (required embedded subtitles with no
  subtitle language). Seed before creating the rows under test: a save that changes the anime
  defaults decides every anime hold again (#791).
- A test picks the media server through `Cinder.ConfigCase` too: `store_media_server_type/1`
  writes the type row without `Cinder.Settings.put/2`, which would swap the global impl off the
  Mox mock for the rest of the run. `put_plex_url/1` and `put_media_server_bootstrap/1` set
  process-global state (an OS env var, the overlay's boot capture), so only an `async: false`
  module calls them. All three restore on exit.
- Each committed movie or episode file queues a subtitle task on the one shared
  `Cinder.Subtitles.Fetcher`. `Cinder.DataCase.setup_sandbox/1`, which `DataCase` and `ConnCase`
  run, drains the Fetcher with `Cinder.DataCase.drain_subtitle_fetcher!/1` when each test ends,
  before the sandbox owner stops. A task left queued used to run inside a later test and, once
  that test turned subtitle languages on, use up its provider expectations (#685, #1028). The
  drain waits through `Cinder.LibraryStubs.await_subtitle_tasks/0`, which waits
  `Cinder.Test.DiskTask.timeout_ms()`, since a task can write its manifest through a Disk
  subprocess.
- That drain runs after the test's own `on_exit` callbacks and after its Mox stubs are gone. So
  a test awaits its own tasks in its body with `await_subtitle_tasks/0` when an import it commits
  records sidecar languages, or when it turns subtitle languages on. Left to the drain, such a
  task calls a mock with no stub, or logs `subtitle manifest write failed ... :unsafe_destination`
  once the test has restored its library roots. In a test that is not async, the drain then
  fails the test and quotes every warning-or-above line logged while it ran (#1047). Timing
  decides whether a task is left to the drain, so such a test can pass one run and fail the next.
  An async test's drain only waits, since it can run another async test's task. Put the call
  inside the `capture_log/1` whose output the test asserts: the Fetcher's task does the logging.
- A test that asserts an `:info` or `:debug` line first lets that level through the Logger, in an
  `async: false` module, with an `on_exit` that restores it: `Logger.put_module_level/2` on the
  module that logs, as `Cinder.Books.BibliographyRefresherTest` does, or `Logger.configure/1`
  with `:level`, as `Cinder.Notifier.LogTest` does. The suite's Logger level is `:warning`
  (`config/test.exs`), and the `:level` option of `capture_log/2` and `with_log/2` filters
  only its own capture, so while neither the module level nor the Logger level admits the line,
  the capture reads `""` whatever its own `:level`. On #1658 the author found this only after
  a red run and a search of other tests.
- `:sys.get_state/1` on a running server orders only the test process's own messages to it, as
  `Cinder.SyncWorkerHelpers.cast_units/2` says. A cast from a process the test just started can
  reach the server after the test's `:sys.get_state/1` call: in four runs of a probe that started
  a `Task` to cast and then read the state, 999 or 1,000 casts of 1,000 were missing. Before a
  test counts on the order of requests that such processes queue, it polls the state until each
  one shows, as `await_seen/3` in `Cinder.Acquisition.IndexerSource.Native.LeaseTest` does. A
  `refute_received` of a message that a granted process would send after the grant passes while
  that message is still on its way, so read what the server decided from its state instead,
  as that test's `holder_pid/2` reads the slot's holder. On #1770 (for #1655) the Standards
  review found both in the first `LeaseTest`, and the fix took a review round and a re-check.
- `Native.Lease` runs once per test process, one per partition of a bare `mix test`, and keys
  each slot by indexer id. A test's sandbox rollback lets the next test's first indexer take the
  same id. A test that leaves a spacing longer than the test config's `spacing_ms` on an indexer
  restarts the lease and `Native.Lease.Carry` in `on_exit`, from an `async: false` module, as
  `Cinder.Acquisition.Indexer.CardigannRetryDelayTest` does, so no test of another module asks
  the lease meanwhile. A lease restarted alone carries the gap (#1771). On #1671
  (PR #1836) a test of a 60 s `requestDelay` left that gap behind, and the next test with an
  indexer of that id timed out at 60 s.

### Filesystem

- A lock test runs the waiter in another process than the holder: the lock id carries `self()`
  and `StagedImport.run/1` is re-entrant, so a waiter in the holder's process never blocks. A
  short `refute Task.yield(task, 100)` shows it blocked (`Cinder.Library.StagedImportTest`,
  "run/1"). After the release, the waiter wakes at its next `:global.trans/2` retry, a random
  sleep whose ceiling doubles from 250 ms to 8 s. What sets the await is how long the lock stays
  held after the waiter starts: the default 5 s covers a few hundred ms, and a hold of seconds
  needs about 15 s. When the holder reaches a Disk subprocess, as a whole `TvPoller.poll/0`
  import does, the waiter awaits with `Cinder.Test.DiskTask.await/1` instead (next bullet).
- A test file that reaches a `Cinder.Library.Filesystem.Disk` subprocess (through Disk,
  `stub_with(FilesystemMock, Disk)` or `Cinder.Test.BarrierFilesystem`) waits past the test-env
  Disk bound. It awaits every task with `Cinder.Test.DiskTask.await/1`, and passes
  `Cinder.Test.DiskTask.timeout_ms()` to every `assert_receive` of a `{:filesystem_barrier, ...}`
  message and of any other message its task sends after a Disk call. `Task.await/1`'s 5 s
  default, and the 15 s waits it replaced, failed a slow helper start as a `Task.await` exit
  (#1012). A barrier message comes only after the Disk calls the paused task ran first, so a 5 s
  or 15 s wait fails the same start as a missing message (#1034).
- Inject a one-time filesystem failure with `Cinder.Test.BarrierFilesystem.fail_once/1` or
  `fail_in_order/1`. Each fails the test when the failure never fired. A failure armed by hand
  with `Application.put_env` gets no such check: keep that for a failure that must stay armed.
- A failure fires on the first matching operation whose source contains `source_contains` and
  not its optional `excludes`. A bound reports the path it was opened or created at as its
  source. Only a bound created outside the library roots reports its `/proc/<pid>/fd/<n>` path.
  A file's path contains its directory's, so a failure meant for a directory's close excludes
  the files inside it, as `directory_close_failure/1` in `Cinder.Test.SidecarTransactionCase`
  does.
- The identity probes that verify a subtitle exchange close bounds on the same paths. Arm a close
  failure meant for after the exchange from a barrier, as `fail_close_after_exchange/4` in
  `Cinder.Test.SidecarTransactionCase` does.
- A barrier armed with `phase: :before` also matches the operation's after-phase pause, so on an
  operation that pauses on both sides (every one `BarrierFilesystem` pauses before, except
  `chmod`, `mkdir_exclusive` and `open_bound`) the task pauses twice. Give it `once: true`, as
  `use_barrier/1` in `Cinder.Test.SidecarTransactionCase` does, or the task waits on a second
  release the test never sends.
- In a mocked-filesystem test, an `lstat` stub that returns a `%File.Stat{}` sets
  `type: :regular`: the struct defaults it to `nil`, which `Cinder.Library.StageEngine` refuses at
  the destination as `{:unexpected_destination_type, nil}`. For a fresh import, use
  `Cinder.LibraryStubs.stub_import_ok/1` or answer `lstat` with its `import_lstat/2`. For an
  occupied destination, answer that path with `type: :regular` and fall back to `import_lstat/2`
  for the rest. Match a staging candidate with `candidate_path?/1` or `candidate_marker/0`, never
  the literal, and settle a staged import as a catalog writer does with `commit_staged/1`.
- A test that reaches `Cinder.Subtitles.SidecarTransaction.replace/4`, such as a subtitle fetch
  that commits its sidecar, needs a real library: its `AtomicFile` reads and stats the staged
  and target files with `File` calls, which no `FilesystemMock` stub answers. Point the root
  settings at `tmp_dir`, `stub_with(Cinder.Library.FilesystemMock, Disk)`, then re-stub only what
  the test is about. `use Cinder.Test.SidecarTransactionCase` gives a `SidecarTransaction*Test`
  module a `tmp_dir` library on the real `Disk` instead, set as the `:filesystem` itself rather
  than through the mock.
- Release a barrier inside the log capture whose output the test asserts: send `{ref, :continue}`
  from the `capture_log/1` or `with_log/1` function. The paused task logs as soon as it resumes,
  so on a slow runner a release before the capture prints the warning to the console and the
  capture reads `""` (#969).
- A migration test that runs on its own `Ecto.Repo` starts it with
  `Cinder.MigrationRepoHelpers.start_repo!/2`, which waits for the repo's one connection to open.
  A statement sent right after `start_supervised!/1` queues behind that open, and on a loaded
  runner the pool dropped it on `queue_timeout` (#963).
- A list built from a directory listing (`File.ls/1`, `Cinder.Library.PathPolicy.walk/2`,
  `Cinder.Library.Filesystem`'s `find_files/1`, so `Cinder.Library.Sidecars.files/1` too) comes
  in the order the disk returns. That is creation order on the btrfs dev host and can be any
  order on CI, so neither a local nor a CI pass proves a test ignores it. A test compares such a
  list sorted unless the code under test sorts it (#919).

### Deadlines and subprocesses

- A test that shrinks a deadline so a call waits it out (`:walk_timeout_ms`,
  `:adoption_scan_timeout_ms`, `:health_probe_timeout_ms`, a `timeout_ms:` option) runs only that
  call under the shrunk value. A health sweep runs many probes in one call, and an adoption scan
  walks every library root in one, so shrink only the hung probe's or root's deadline with a map:
  `%{"indexer" => 200}` (`Cinder.Health` moduledoc), or `%{wedged_root => 300}` keyed by the
  root's expanded path (`scan_timeout_ms/1` in `Cinder.Library.Adoption`). Every call meant to
  finish gets a deadline with headroom for a loaded host: 10 s, as `SafeWalkTest` sets it, or 30
  s in `Cinder.Library.BoundedWalkTest`, whose waits on a guard meant to answer get 20 s in all
  (`run/3`'s `:call_timeout_ms`, `:sys.get_state/2`). A comment calls such a deadline headroom,
  since no run shows that a host cannot miss it. On #1509 (PR #1583) a Standards review flagged
  "a deadline a loaded host cannot miss", copied from this bullet into a test comment, as a
  claim no run backs: a fix commit and a re-check. A refusal meant to come at once runs under
  that same deadline, with an `elapsed` assert below half of it, so a refusal that waited the
  deadline out fails it. That assert is for a refusal whose result matches the deadline's own.
  When the test's match on its result already tells the expected ending from the deadline, the
  test needs no `elapsed` assert: `Cinder.Download.Client.FetchErrorTest`'s Mint refusal matches
  `:invalid_request_target`. On #1118 a healthy library root ran under the same 300 ms as the
  wedged one, missed it on the loaded runner and turned `main` red: 43 minutes from
  the red run to the fix's merge. On #1512, in full local runs at load 60 to 64 on 16 CPUs,
  `BoundedWalkTest` missed its old 10 s deadline once and its guards' 5 s defaults three times.
- A task that a shrunk deadline kills can die before its stub runs, since a loaded runner can start
  it past the deadline. A test that reads that stub's report (its pid, a message) passes without
  it. `Cinder.HTTPPolicyTest` proves the kill through the pid a telemetry event gives it, so it
  reads the report with `after 0` ([ci.md](ci.md) "Wall-clock tests"). A test whose only way to the
  task is that report waits long enough that a stub the code left alive still reports, such as 1 s.
  An `after 0` returns before a report still on its way. On #1123, with each probe started 300 ms
  late, an `assert_received` of the killed probe's pid failed, and a helper process that waited for
  that pid without a bound held a healthy probe until its 15 s budget ran out.
- A shell stub a test writes under its `tmp_dir`, such as an `erl` stand-in, names its own files
  through `$0`, as `"$0.pid"` in `Cinder.Test.OsProcess.assert_deadline_kill/4`'s stub. ExUnit
  builds `tmp_dir` from the module and the test name, apostrophes and parentheses included, and
  each apostrophe closes or opens a quote in a path interpolated inside single quotes. By the
  count and place of the apostrophes in the script and of what sits between them, the shell stops
  on a syntax error, or each such path names another path. Either way no record lands at such a
  path, which reads as a stub the deadline killed before it wrote one (`OsProcess.await_record/1`
  answers `:none`). On #1845 (PR #2045) the helper's tests that ran a stub and held one apostrophe
  in their names ("attempt's", "stub's", "deadlines'") failed this way until the stub took `$0`.
- A probe meant to answer after its deadline answers on a signal the test sends only after 10 s
  with the probe still alive, never after a sleep or a loop that spins until a clock time: a caller
  that wakes late reads a reply that came after the deadline. Every probe the test holds back
  meanwhile gets a budget longer than the test can hold it. On #1123 a probe that slept 500 ms
  against its 200 ms budget read `:ok` with the caller woken 400 ms late. The #1123 cases in this
  bullet and in the killed-task bullet above took a review and two re-check rounds, about 47
  minutes from the first finding to the last fix.
- A test that a request ends at its `receive_timeout` sends it to `Cinder.Test.SilentServer`, a
  127.0.0.1 socket that never answers, through `req_options` that set `retry: false` and no
  plug. The `Req.Test` plug never applies `receive_timeout`: a stub that answered 500 ms late
  under a 100 ms `receive_timeout` still returned `{:ok, _}`. Req's default retry turned a
  100 ms timeout against the socket into 7.4 s. In `libre_translate_test.exs` the match on
  `%Req.TransportError{reason: :timeout}` is the check: `bounded_request/2`'s 60 s deadline ends
  the call on `{:error, :request_timeout}` instead. Its elapsed bound is 30 s, well under that
  deadline: a 5.2 s bound failed on the CI runner, where its call with a 200 ms `receive_timeout`
  took up to 15.3 s (#1443).
- A `plug:` stub, including `Req.Test`'s, never sees a body that `Plug.Parsers` refuses. Req's
  `run_plug` step parses the body before the stub runs, with parser options it builds
  itself (`deps/req/lib/req/steps.ex`), so no stub can raise the limit. On a POST, PUT,
  PATCH or DELETE these bodies raise `Plug.Parsers.RequestTooLargeError`: a JSON body
  (`application/json` or `+json`) over 8,000,000 bytes, a urlencoded one over 1,000,000, and
  a `multipart/form-data` or `multipart/mixed` one whose parts pass 8,000,000 bytes. Plug
  adds an estimate of each part's headers to that count, so one 7,999,900-byte part
  that Req's `form_multipart` builds already fails. A part with no filename that holds
  non-UTF-8 bytes can raise `Plug.Parsers.BadEncodingError` instead: Plug checks the bytes
  it read before the limit. `Cinder.HTTPPolicy.bounded_request/2,3` returns either error as
  `{:error, {exception, stacktrace}}`, and a bare `Req` call raises it. A body of any other
  content type or method reaches the stub whole: `Req.Test.raw_body/1` returns all of it, while
  `Plug.Conn.read_body/1` stops at 8,000,000 bytes with `{:more, ...}`.
- A child process inherits the suite's own priority, and that priority differs by route. On the
  dev host, `nix develop -c mix test` runs at nice 16, the idle I/O class and `SCHED_IDLE`
  (ananicy-cpp's `nix` rule). CI runs at nice 0 and the default class. A test of a subprocess's
  niceness or I/O class compares it with the suite's own. That check proves little at nice 16
  and the idle class, since nice stops at 19 and the class is already idle, so the test also
  pins the exact command line with `Cinder.Test.PriorityShims`' recording shims on `PATH`, as
  `Cinder.Library.MediaInfo.FfprobeTest` "whole-file reads" does (#862).
- `System.cmd/3` and `Port.open/2` unset a variable whose `env:` value is `""`. A test of the
  empty-value case sets it inside a `sh -c` script, such as `VAR= <cmd>` or the `:env` option
  of `Cinder.Test.ChildVM.open/4`. On #1537 a formatter mutant survived a test
  that passed `""` through a port's `env:`.
- A test whose `Cinder.Test.ChildVM` child (`open/4`, or `run/4` through `:on_line`) waits for
  a file the test writes or a signal it sends has the child print `System.pid()`, and registers
  an `on_exit` that kills that pid right after it reads the line, as `child_run!/2` in
  `test/mix/test_partitions_test.exs` does. The port's `os_pid` is the `sh` that starts the
  child, not the child. A test that fails before it acts leaves the child running, and the next
  run of the test gets the same `tmp_dir`, which the child still writes into. On #1986 (PR
  #2034) a mutant run left such a child, which wrote two extra lines into the next run's events
  file and failed it. A child that reads its stdin from the port or from a `:stdin` FIFO the
  test holds open needs no kill: it reads end of file once the test process exits.

### Fences

- A fence matches the scanned language's syntax, not its lines or substrings. An Elixir fence walks
  the AST from `Code.string_to_quoted/1` (`code_health_test.exs`). A fence on which modules a
  module calls walks instead the Erlang abstract code in the module's `.beam` debug info, where the
  compiler has expanded every alias and import
  (`test/code_health/series_identity_sync_calls_test.exs`). A workflow fence parses the YAML with
  `yaml_elixir`. For a file whose grammar has no parser in the deps and is too large to copy, such
  as a Dockerfile, read only the part of the file that holds what the fence checks and where each
  line is one whole statement, and fail on every form there that the reader cannot read.
  `test/code_health/beam_version_pins_test.exs` reads only the lines before the Dockerfile's first
  `FROM`, where Docker allows only `ARG`, and fails on a line there that continues onto the next.
  When no such part holds the pin, scan the whole file and fail on every mention but the pin line
  and the one reference form: `test/code_health/tailwind_dockerfile_pin_test.exs` does so for
  `ARG TAILWIND_VERSION`, after the builder's `FROM`, and allows only `${TAILWIND_VERSION}`; start
  a new whole-file fence from its fixtures. Give a fence fixtures for the pattern split across
  lines and for the pattern inside a comment and inside a string. On #1039, a per-line fence
  flagged prose, then a trailing comment, and missed a call split across lines: two re-check
  rounds, about 40 minutes, before it tokenized. On #1040, a Dockerfile reader that copied
  BuildKit's heredoc, continuation and escape rules took two review rounds, 14 minutes, before it
  took that route. On #1077, the whole-file reader and its first two fixes passed forms the issue's
  rules let through: a name spelled with quotes, escapes or expansions, which Docker or the shell
  resolves; a `#` line in a heredoc body, which Docker keeps; an escape character where Docker
  applies none (`` ` `` with no `# escape=` directive, or the end of a heredoc body line). Three
  review rounds, about 50 minutes from the first finding to the last fix, found them.
