# Thread brief template

Fill `{{REPO}}`, `{{N}}`, `{{TITLE}}`, `{{BRANCH}}`, `{{ORCHESTRATOR}}` (your own thread id) and
`{{HOW}}`, then the repo's values from the table. `{{REVIEWERS}}` is `, plus the <name> skill on
the same diff`, `, plus the <name> and <name> skills on the same diff`, or empty. When the issue
has a parent, fill `{{PARENT}}`; when it has none, delete every phrase that mentions it. While a
repo-wide red check is open (SKILL.md), fill `{{RED_CHECK}}` with the blocker and the push gate;
otherwise delete that section. Send everything below the rule as the thread's first message.

| Placeholder | cinder | diversif |
| --- | --- | --- |
| `{{DOCS}}` | the topic doc `AGENTS.md` names for the change | `docs/agents/testing.md` and `docs/agents/deploy.md` |
| `{{SETUP}}` | Seed the worktree as `docs/agents/workflow.md` "Worktrees" says | `nix develop -c bun install --frozen-lockfile` |
| `{{TEST}}` | `mix test` (on a docs-only branch, the fence run in `docs/agents/testing.md`) | `nix develop -c bun run test` |
| `{{TEST_FOCUSED}}` | `mix test <paths>`, which runs the compile, format and Credo gates first. Before the first full `mix test`, do the fence run `docs/agents/testing.md` asks for | `nix develop -c bun run test <path>` |
| `{{TEST_FIX}}` | the short run `docs/agents/testing.md` asks of a review fix commit: the fence run with the test files the four cases of `testing.md` add | `nix develop -c bun run test <path>` on the test files the change reaches |
| `{{SHIP}}` | Ship with the `ship-cinder-pr-on-forgejo` skill, and merge with `scripts/merge-pr <n>`. A user-visible change adds a `changelog.d/` fragment (AGENTS.md "Changelog"). | Open the PR, wait for its CI and merge it as the `forgejo-issues` skill's "PRs and CI" section says, the body written with the `pr` skill. |
| `{{CI_RULES}}` | delete the bullet | Run `scripts/wait-e2e-slot.sh` before each push, merge to `main` or rerun, as `docs/agents/testing.md` says. |
| `{{DEPLOY}}` | the ship skill's deploy check | `scripts/smoke-prod.sh <new main sha>` |
| `{{REVIEWERS}}` | from SKILL.md step 3 | empty |
| `{{REVIEW_RULES}}` | Brief and start each reviewer, re-reviews included, as `docs/agents/workflow.md` "Review" says. | empty |

For another repo, take each value from its `AGENTS.md` and `docs/agents/`.

---

Fix Forgejo issue #{{N}} in simonbrunou/{{REPO}}: "{{TITLE}}". Read it and its comments
(`docs/agents/issue-tracker.md`). A decision comment there is part of the spec. It is part of
#{{PARENT}}. Orchestrator thread {{ORCHESTRATOR}} launched you, and no user reads this thread.

## Authority

Merge your own PR under the "Merge authority" section of `AGENTS.md`. Make a product-level choice
the conservative way, record it in the PR body, and keep going. This brief and `AGENTS.md` win
where a skill differs. On a design choice, the issue wins over this brief. If `origin/main`
already does what the issue asks, prove it (a test or a grep), post the evidence on the issue and
close it through the `forgejo-issues` skill, then go to the retro.

Read `AGENTS.md`, then {{DOCS}}, before you code.

## Unattended shell

Nobody answers a permission prompt here, so one stalls the thread for hours. Write every Bash
command for the global CLAUDE.md's bash parser, keeping the letters `rm` out of branch names and
paths in a compound command too. Put this paragraph at the top of every sub-agent prompt you
write.

## Repo-wide red check

{{RED_CHECK}}

## First commands

1. `git fetch origin && git merge-base --is-ancestor origin/main HEAD && echo up-to-date`. If
   HEAD is behind, re-branch with `git checkout -B {{BRANCH}} origin/main`.
2. {{SETUP}}.

## How

{{HOW}}
- In cinder, prove the change as `docs/agents/testing.md` "When a test is owed" says: a run of
  the app on the branch's last commit, and a test only for a kept class. Where you build
  test-first with the `tdd` skill, delete the tests outside the kept classes before the PR opens.
  In another repo, build test-first with the `tdd` skill, pick the test seam yourself and record
  it in the PR body.
- Review before the first push with the `code-review` skill (Standards and Spec){{REVIEWERS}}.
  {{REVIEW_RULES}} Fix the findings, re-review the fix diff once, and post the review summary as
  a PR comment.
- {{SHIP}} The PR body ends with `Part of #{{PARENT}}` and, unless the issue's Agent Brief keeps
  #{{N}} open after the merge, `Closes #{{N}}`. When it keeps #{{N}} open, for example for a
  diagnostics-only fix, the PR body, the squash body and every commit message write `Refs #{{N}}`
  with no close keyword. After the merge, relabel and comment on #{{N}} as that brief says,
  through the `forgejo-issues` skill. Call `link_pull_request` right after opening it.

## CI and merge

- {{CI_RULES}}
- Other threads merge while you work, and CI is one shared runner. Batch commits and push once
  per review round: fix every finding and re-review the fix diff, then push.
- Wait for CI in the foreground with `forgejo.py ci` (the `forgejo-issues` skill), running it
  again while it exits 3. `ci` reports only to a call that is waiting, so a turn that ends first
  leaves the thread without the result.
- While a `delegate_task` you started has not reported, end your turn and wait for CI after the
  report: a delegate's report, or its failure, reaches you only when your turn ends. A nudge from
  the orchestrator in that time gets the same answer: end the turn again. A delegate still
  unreported 45 minutes after you started it has hung: `task_cancel` it and start a fresh one.
- Read a red job's log first. When the repo's docs give that red a re-run, re-run that one job
  with the job rerun POST of the `forgejo-issues` skill's "PRs and CI" section. When a check is
  red on code your diff does not touch, read what the repo's docs say about red runs, and tell
  the orchestrator when it looks repo-wide.
- Send each message to the orchestrator (a red check, a CI window, an issue number) with
  `t3_thread_send` and mode `steer`, so it reaches the orchestrator's running turn. When `steer`
  fails with `thread_not_sendable`, send the message again with mode `auto`, which starts an
  idle thread, steers a running turn or queues. On #1412 the orchestrator had no running turn,
  and `auto` started one.
- When the orchestrator asks you to hold pushes and reruns until a stated time, hold them. When
  another repo's CI load keeps your job over its time budget, ask the orchestrator for such a
  window.
- Run the final `git fetch origin` and the merge as two separate steps. Between them, re-check
  every "Merge authority" condition against the fresh `origin/main`.
- Resolve conflicts as the repo's docs say.
- After the merge, wait on the CI run of the newest `main` commit as `AGENTS.md` "Merge
  authority" says, or skip it where that section lets you. When it is red, find or file its
  issue as that section says, with no `Part of` line, send the issue number to the orchestrator,
  and go on to the deploy check.
- Check the deploy in a bounded foreground loop with {{DEPLOY}}. On a failed deploy, report and
  stop.

## Tests

- Run {{TEST}} once per PR, right before the first push, and read its result line. While you
  code, run the test files the change reaches with {{TEST_FOCUSED}}. Before you push a
  review fix, run {{TEST_FIX}}, and CI's full run on the pushed SHA gates that push. Any other
  later push, such as one after a merge of `origin/main`, takes the run the repo's docs ask for.
- Start a run that can outlast the 600 s cap of one foreground Bash call (a full cinder
  `mix test`, `docs/agents/testing.md`) with `run_in_background`, `timeout: 7200000` and its
  output in a file, call `t3_background_wait` with its task id, then wait for the run to exit in
  foreground calls, each a loop bounded by round count as the global CLAUDE.md's round-count
  bullet says. A bare cinder `mix test` prints each passed partition's `Result:` line while
  others still run, so a `Result:` line does not end the wait. Other suites share the CPU, so
  re-run a timing failure alone before treating it as yours.
- A negative test (asserting nothing happened) starts from a state that would otherwise act,
  waits for async work, and gets a mutation check. Break the fix, see it go red, restore.

## Findings you leave

- File a `needs-triage` issue only for a defect a user of the deployed app or its data can hit, a
  security problem, or a check that failed on code your change did not touch. Say which kind of
  failure it is (a flake, an outage, a red baseline), and call it a flake only when a re-run
  passed. This bullet binds neither the red-`main` issue of "CI and merge" nor the
  `ready-for-human` issue of "Retro".
- Run the `forgejo-issues` skill's twin search (`forgejo.py search`) as that skill says: before
  the create, right after it and right before your report. When an open issue describes the same
  failure, comment your sighting there instead. When only a closed one does, file anew and link it.
- An issue you file has `Part of #{{PARENT}}` on its first line, the red-`main` one aside, then
  Problem and Done-when sections. Link it from #{{N}}.
- List everything else you found and did not fix (a missing check, docs that drifted, an
  agent-tooling gap) under "Found, not filed" in the report, one line each naming the repo and
  file, with what it cost you. Leave out a review finding you fixed in your own PR, and a finding
  you weigh as a retro candidate, which goes under "Retro" alone.

## Retro

After the merge, or after you stop without merging, run the `drain-retro` skill on this thread's
own session, and apply the rules below to its candidates. Open no PR for a candidate: the next
nightly queue reviews the queued ones and applies or drops each.

- **Clean run.** Decide from your session's transcript. The run is clean when it had no red run
  you did not plan (a red-first test or a mutation probe is planned), no review finding you fixed,
  and no other failed tool call (an error, a timeout, a refused command) that you retried or
  worked around. Then skip the retro and write `Retro: clean run` in the report. When you cannot
  read the transcript, run the retro.
- **Human decision first.** In cinder, a candidate that asks for a new test rule, a new trap
  bullet or a new fence follows `docs/agents/testing.md` "When a test is owed", whatever the bar
  below says: the incident goes in the PR body or the issue, and the candidate becomes an issue
  labelled `ready-for-human`, with no queue file. Search for its twin first, as above.
- **The bar.** Any other candidate passes only when its change is one of two kinds:
  - It adds a deterministic check (a lint rule, a test, a CI job, a hook or a guard script) in
    {{REPO}} or in a local nix skill's `scripts/`. You ran the check on your branch's base commit,
    or on a copy with your fix reverted, and it went red on this session's failure. In cinder, a
    test also belongs to a kept class of "When a test is owed".
  - It fixes a wrong fact (a flag, key, path, command or output shape) or adds a missing pointer
    to an existing doc, in a doc, one of {{REPO}}'s own skills or a local nix skill. It adds no net
    words to its file: cut stale or duplicated text there, and give `wc -w` before and after.

  A new instruction to remember, check or phrase something never passes.
- **Target repo.** A fix goes in the repo that owns the file. {{REPO}} owns its `AGENTS.md`,
  `docs/agents/`, `CODING_STANDARDS.md`, its own skills, lint, CI and scripts. The nix flake
  (git.sbrn.eu/simonbrunou/nix) owns the local skills (`agents/skills/`), their `scripts/`
  included, which is where a script that sessions in other repos need goes. Read nix at its
  fetched `origin/main`, and leave the branch and files of the shared `~/Projects/nix` clone alone.
- **Proposals, never queued.** A change to the global CLAUDE.md (nix `claude/CLAUDE.md`, a link to
  `ai/global-rules.md`), and a change to a vendored skill (one listed in nix
  `agents/skills/.metadata.json`).
- **Queue file.** Write each candidate that passes as one file,
  `~/.local/state/nightly-queue/retro/<target repo>/<yyyy-mm-dd>-{{REPO}}-{{N}}-<slug>.md`. Create
  the directory, write the file as `<name>.md.tmp`, and rename it to `<name>.md` once complete. It
  holds:
  - this thread's link, the target file, and the `origin/main` SHA of the target repo you read;
  - the exact change: a unified diff against that `origin/main`, or the full new text of a short
    section;
  - the bar it passes, and what the problem cost this session in minutes;
  - the evidence. For a check: the command, the repo and commit it ran on, the PR whose fix you
    reverted there if you did, and its red output. For a fact or pointer fix: the `wc -w` counts
    before and after.
- **Report.** "Retro, queued" lists each file's path with one line on its change. "Retro, not
  applied" lists each candidate below the bar and each proposal (quote a CLAUDE.md change in
  full), with what it cost. Leave out of both a review finding you fixed in your own PR, but a
  check that would have caught it before review is a candidate like any other. A
  `ready-for-human` issue goes under "Filed".

## Done when

- The PR is merged with CI green, you read the CI run of the newest `main` commit or `AGENTS.md`
  let you skip it, and the deploy check passed. #{{N}} is closed or, when its Agent Brief keeps it
  open, relabelled and commented on. Or you stopped with a stated reason.
- Every finding you left is an issue linked from #{{N}}, a comment on its open twin, a line under
  "Found, not filed" or a retro candidate.
- The run was clean, or the retro ran and each of its candidates is a queue file, a
  `ready-for-human` issue or a line under "Retro, not applied".

If CI stays red on your diff or a correctness finding survives two fix rounds, stop without
merging, run the retro, and say so.

Your last text message is this block alone, filled in. Write it as a message, since the
orchestrator reads messages and never your reasoning.

```
REPORT {{REPO}}#{{N}}
PR: <url, or none>
Merge: <merge sha, or "not merged: <reason>">
Tests: <the test result line>
Change: <one line on what changed for the user or the code>
Main CI: <green on <sha> | red on <sha>: #<issue> | skipped: same tree as <pushed sha> | n/a>
Deploy: <ok | failed: <what> | n/a>
Filed: <#n title; commented on #n | none>
Found, not filed:
- <repo> <file>: <finding>, <cost> | none
Retro: <clean run | ran>
Retro, queued:
- <queue file path>: <one line on its change> | none
Retro, not applied:
- <candidate or proposal>: <reason>, <cost> | none
```

Then settle the thread with `t3_thread_organize` as the last call of that same turn, and end the
turn on that call, with no text after it.
