# Cinder

Cinder is a single-household, self-hosted Phoenix/LiveView app on SQLite that replaces the
Sonarr/Radarr/Seerr loop and Readarr/Bookshelf: request a movie, TV series, e-book or audiobook,
and Cinder finds, downloads and imports the best release into Jellyfin/Plex, Booklore or
Audiobookshelf.

## Commands

- `mix test` is the only green gate. CI runs it on each push to a PR and to `main`, and you run it
  before a branch's first push. Wherever these docs ask for a local `mix test`, a docs-only branch
  does the fence run instead ([testing.md](docs/agents/testing.md)). The alias runs
  `compile --warnings-as-errors`, `format --check-formatted`, `credo --strict`, then
  `test --warnings-as-errors`, which also fails on a compiler warning from a test file.
- A bare `mix test` runs those gates once, then the fences of [testing.md](docs/agents/testing.md)
  "The fence run" alone, and stops there when one fails. Then it runs the suite in
  `CINDER_TEST_PARTITIONS` partitions (default 4), each a process with its own database file and
  its own copy of the build folder.
  It prints a failed partition's output last and exits non-zero, and
  `mix test.unchecked --failed` then reads the failures manifest one process would have left.
  `CINDER_TEST_PARTITIONS=1`, a path argument, or a switch outside the
  pass-through list in `Cinder.TestPartitions` (`test/support/test_partitions.ex`) runs one
  process, with no separate fence run.
- Mix and Hex manage dependencies. The Elixir/OTP toolchain comes from the Nix flake dev shell;
  if `mix` is not on `PATH`, run `nix develop --command mix test`.
- Before the first `mix` task in a fresh worktree, install its dependencies with
  `scripts/seed-worktree` ([workflow.md](docs/agents/workflow.md) "Worktrees").

## Topic docs

Read the matching doc before you act:

- [Architecture](docs/agents/architecture.md): before code that calls an external service or a
  subprocess, writes under a library root, writes a movie, episode or book status, creates a
  request, adds a table or column, runs in the background, or changes which TV search result is
  picked or skipped.
- [Configuration](docs/agents/configuration.md): before adding a setting or env var, or touching
  secrets, a sign-in flow, `/settings`, the auth plugs or `/api/v1`.
- [Testing](docs/agents/testing.md): before adding, changing or deleting a test, answering a
  review finding about a missing test, writing a mutation check or migration, running `mix test`,
  or calling a task done.
- [Workflow](docs/agents/workflow.md): before starting a feature, an audit or a review, filing an
  issue, opening a PR, or cutting a release.
- The `writing-for-agents` skill, then [workflow.md](docs/agents/workflow.md) "Agent docs":
  before your first edit to `AGENTS.md` or a `docs/agents/` file.
- "Tool claims" in [workflow.md](docs/agents/workflow.md): before writing what a tool or
  Cinder's own code prints or does, in any doc, moduledoc, comment, test name or changelog
  fragment.
- [CI](docs/agents/ci.md): before editing `.forgejo/workflows/`, running the browser scripts of
  `.github/scripts/` on the host, reading a red CI run, re-running CI, or merging.
- [Subtitle sync](docs/agents/subtitle-sync.md): before changing `Cinder.Subtitles.Sync`, its
  engine or its timing rules.
- [Code navigation](docs/agents/code-navigation.md): before finding callers or dependents in
  `lib/` or `test/`, or serving or inspecting the dev app.
- [History](docs/agents/history.md): when you need the reason behind a past decision, or what is
  left on the roadmap.

## Changelog

A PR with a user-visible change adds one fragment, `changelog.d/<number>-<slug>.md`.
[changelog.d/README.md](changelog.d/README.md) says which PRs need one and how to write it.
`CHANGELOG.md` changes only in a release.

## Merge authority

Agents may merge their own PR without asking once all three hold:

- a code review ran on the diff (the `code-review` skill) and its real findings are fixed, nits
  aside (the global agent rules define a nit);
- CI is green on the PR's pushed SHA, where a `skipped` `CI / container (pull_request)` counts
  once `scripts/merge-pr` accepts it;
- the pushed SHA has no conflict with `origin/main`. Right before merging, run `git fetch origin`,
  then check that `git merge-tree --write-tree origin/main <pushed SHA>` exits 0.

A Renovate security PR, whose title ends in `[security]` and which updates `mix.lock` only, merges
on the same three conditions and every step below, without asking: the agent that meets it
reviews it, adds its changelog fragment and merges it ([ci.md](docs/agents/ci.md) "New
advisory").

The pushed SHA is the PR's head on Forgejo, which `git ls-remote origin refs/pull/<n>/head`
prints. It is the API's `head.sha` that `scripts/merge-pr` reads. A local checkout can hold
commits that were never pushed, or sit on `main` when you merge another thread's PR. Merge with
`scripts/merge-pr <n>`, run from a checkout whose `scripts/merge-pr` and `scripts/merge-fences`
are `origin/main`'s: a branch's older copy leaves out the checks `main` added since. It stops on
a differing copy and prints the commands that take `main`'s. It checks the last two conditions
on the pushed SHA, the `CHANGELOG.md` rule below, and the `code_health_test` line cap, the
migration versions and names, and the fences below on the merged tree, then merges pinned to
that SHA. It cannot check the review. Its header lists each check and flag, and its squash stops
(a title ending in another `(#N)`, several non-merge commits) print the fix.

A merge hold stops every `scripts/merge-pr` run, `--dry-run` and Renovate `[security]` merges
included: an open issue labelled `merge-hold`. A deploy interrupted #1690's first parity run.
The hold covers every merge, even one you expect Coolify to skip. Before a long prod run over
`bin/cinder rpc`, such as
`Cinder.Indexers.ParityRun.run/1`:

1. Open an issue, or label an existing one, `merge-hold`, naming the run and when you expect it
   to end.
2. Fetch `origin/main` and follow "Verify the prod deploy" in `ship-cinder-pr-on-forgejo`.
   Require a healthy image at that head or proof that only excluded documentation separates
   the running image from it. Require no queued or in-progress production deployments.
   Fetch again before starting. Repeat the checks if a deploy was pending or the head moved.
   A merge can pass its last hold check before you set the hold.
3. Start the run.
4. Once the run returns or fails, close your hold issue. Merges resume once no open issue carries
   the label.

The script reads the hold before it reads the PR and again right before each merge POST. It also
stops when the repo has no `merge-hold` label, since Forgejo answers every open issue for a label
name it does not know. When it stops on a hold another thread set, wait for that issue to close or
report the hold: only the thread that set a hold closes its issue.

A branch behind `main` with no conflict merges as it is, with no sync and no CI re-run. The
accepted risk is that two PRs that pass apart can break `main` together. After every merge, the
merging agent checks whether to wait for `main`'s CI run, which shows that break:

1. Run `git fetch origin`. `scripts/merge-pr` printed the merge SHA as `MERGED: #<n> as <sha>`.
2. Run `git rev-parse <merge SHA>^{tree} <pushed SHA>^{tree}`.
   - Two different hashes mean the merge holds files CI has not tested together. Wait as step 4
     says.
   - The same hash twice means the merge commit holds the files that the PR's CI passed, since
     that run checks out the pushed SHA itself. Skip the wait only when step 3 exits 0: on #1221
     the wait held the thread about 50 minutes.
3. On the same hash, run
   `MIX_ENV=test mix run --no-start scripts/check-push-repeats-pr.exs <pushed SHA>`. The skip
   holds only while the `push` run on `main` repeats the PR run's jobs and steps, the
   `container` job aside: the push run skips it ([ci.md](docs/agents/ci.md) "What runs"). The
   check reads the workflows, actions and other tracked files at that SHA for a difference
   between the two runs. Exit 0 means skip the wait. Any other exit means wait as step 4 says,
   even though the hashes match. The check exits 1 after lines that name each difference. It
   exits 2 when it cannot check: wrong arguments, a git failure, an unknown SHA, a YAML reader
   that cannot start, an error of its own, or a run without `MIX_ENV=test`. Mix exits 1 when the
   code does not compile. The moduledoc of `Cinder.PushRepeatsPr`
   (`test/support/push_repeats_pr.ex`) lists what it reads, the differences this repo keeps on
   purpose, and what it cannot see.
4. Wait on the `CI / <job> (push)` statuses of `main`'s head ([ci.md](docs/agents/ci.md)
   "Re-running CI" says why), with
`python3 -I ~/.agents/skills/forgejo-issues/scripts/forgejo.py ci cinder --follow main`
([ci.md](docs/agents/ci.md) "Reading a run" says how to run it and where every exit code is
listed). It follows `main` on the forge and ends only on its head. That head is your merge commit
or a newer one. Exit 0 means it is green. Any exit 1 is a red run, whether a job failed or every
failed job reads `Has been cancelled`, which follow mode reports only while `main` still points
at that commit. When the newest run is red, first re-run its red jobs as [ci.md](docs/agents/ci.md)
"Re-running CI" says, which also names the reds that get no re-run. When the run is still red
after that, search the open issues. Unless one already covers that run, file one labelled
`needs-triage` that names the failing job.

When you run the merge-tree check by hand, `not something we can merge` on stderr means the clone
lacks the SHA: run `git fetch origin refs/pull/<n>/head` or correct the SHA, and check again.
`CONFLICT` lines on stdout mean a conflict: merge `origin/main` into the branch, resolve it as
[workflow.md](docs/agents/workflow.md) "Merge conflicts" says, run `mix test`, push and wait for
CI. `scripts/merge-pr` stops on a conflict too, and on a diff that touches `CHANGELOG.md` while
the branch lacks `origin/main`; each of those two stops prints the steps. Once CI is green on the
new pushed SHA, check all three conditions again on it.

A changelog fragment in the PR can go stale with no conflict too. Right before merging, after
`git fetch origin`, run
`git diff --name-only <pushed SHA>...origin/main -- . ':(exclude)test'`. When it lists a file a
fragment of the PR describes, such as code under `lib/` or the `Dockerfile`, or lists
`changelog.d/README.md`, check that fragment against that file and those rules as `origin/main`
has them. Search `origin/main`'s `changelog.d/` again too, as
[changelog.d/README.md](changelog.d/README.md) says. When a sentence no longer holds, fix it,
run `mix test`, push and wait for CI. Then check the three conditions and this one again before
merging. While #1283 was open, #1281 and then #1285 merged and each made a fragment of #1283
stale: each took a fix commit and a CI run.

A fence, a test that scans the sources ([testing.md](docs/agents/testing.md)), can turn `main`
red with no conflict too. A PR merged after a fence PR's CI ran can add a line the fence fails,
and a PR whose CI ran before a fence reached `main` never ran it (#1155, fixed by #1161).
`scripts/merge-pr` runs the fences either side changed on the merge of the pushed SHA with
`origin/main`, through `scripts/merge-fences`, whose header says which files it selects. That
takes up to about 5 minutes, `--dry-run` included, so give each foreground call a 600 s timeout.
When it stops on a fence, run `git switch --detach <pushed SHA>`, merge `origin/main`, fix the
line the output names, run `mix test`, push with `git push origin HEAD:<branch>` and wait for CI.
Then check the three conditions, the fragment check above and this one again before merging.

A production deploy triggered by the merge is approved unless the PR drops or rewrites stored
data. Ask first for a destructive migration or a backfill that overwrites rows. After each
merge, follow "Verify the prod deploy" in `ship-cinder-pr-on-forgejo`. Require the full
merge SHA for an app change.
Accept a documentation skip only with the webhook response and the running image checks
that section requires. A missing deployment alone proves nothing. Keep the CI checks above.

## Agent skills

### Issue tracker

Forgejo issues on git.sbrn.eu/simonbrunou/cinder, through `fj` and the Forgejo API. See
[issue-tracker.md](docs/agents/issue-tracker.md).

### Triage labels

The five default roles: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`,
`wontfix`. See [triage-labels.md](docs/agents/triage-labels.md).

### Domain docs

Single-context: `GLOSSARY.md` and `docs/adr/` at the repo root, created when first needed. See
[domain.md](docs/agents/domain.md).

<!-- Dependency usage rules below are managed by:
     mix usage_rules.sync AGENTS.md --all --link-to-folder deps --remove-missing
     Do not hand-edit inside the markers; put custom guidance above. -->

<!-- usage-rules-start -->
<!-- usage-rules-header -->
# Usage Rules

**IMPORTANT**: Consult these usage rules early and often when working with the packages listed below.
Before attempting to use any of these packages or to discover if you should use them, review their
usage rules to understand the correct patterns, conventions, and best practices.
<!-- usage-rules-header-end -->

<!-- usage_rules-start -->
## usage_rules usage
_A dev tool for Elixir projects to gather LLM usage rules from dependencies_

[usage_rules usage rules](deps/usage_rules/usage-rules.md)
<!-- usage_rules-end -->
<!-- usage_rules:elixir-start -->
## usage_rules:elixir usage
[usage_rules:elixir usage rules](deps/usage_rules/usage-rules/elixir.md)
<!-- usage_rules:elixir-end -->
<!-- usage_rules:otp-start -->
## usage_rules:otp usage
[usage_rules:otp usage rules](deps/usage_rules/usage-rules/otp.md)
<!-- usage_rules:otp-end -->
<!-- phoenix:ecto-start -->
## phoenix:ecto usage
[phoenix:ecto usage rules](deps/phoenix/usage-rules/ecto.md)
<!-- phoenix:ecto-end -->
<!-- phoenix:elixir-start -->
## phoenix:elixir usage
[phoenix:elixir usage rules](deps/phoenix/usage-rules/elixir.md)
<!-- phoenix:elixir-end -->
<!-- phoenix:html-start -->
## phoenix:html usage
[phoenix:html usage rules](deps/phoenix/usage-rules/html.md)
<!-- phoenix:html-end -->
<!-- phoenix:liveview-start -->
## phoenix:liveview usage
[phoenix:liveview usage rules](deps/phoenix/usage-rules/liveview.md)
<!-- phoenix:liveview-end -->
<!-- phoenix:phoenix-start -->
## phoenix:phoenix usage
[phoenix:phoenix usage rules](deps/phoenix/usage-rules/phoenix.md)
<!-- phoenix:phoenix-end -->
<!-- usage-rules-end -->
