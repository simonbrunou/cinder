#!/usr/bin/env bash
# Cinder PreToolUse hook on Bash, wired in the tracked .claude/settings.json.
# test/code_health/claude_session_hook_test.exs runs it.
#
# A partitioned `mix test` waits up to 60 minutes for the host-wide lock, then runs, and a
# background Bash call stops at its `timeout` (docs/agents/testing.md, "timeout: 7200000"). On
# #913 a run cut off at 600000, and on #1959 one at 1800000, each cost a rerun. This hook refuses
# a background call whose command spells `mix test` with no test path, as read below, and a
# timeout under 7200000, and says why on stderr with exit 2, which Claude Code reads as a
# refusal. It refuses a `mix test` it finds in a quoted argument or an `echo` line too. It also
# refuses the one-process forms with no path (`CINDER_TEST_PARTITIONS=1`, `--failed`), for
# which 7200000 costs nothing.
# Any error of its own, a missing jq included, lets the call through with exit 0.
command -v jq > /dev/null 2>&1 || exit 0
input=$(cat)
[ "$(jq -r '.tool_input.run_in_background // false' <<< "$input" 2> /dev/null)" = true ] || exit 0
# jq compares, so a timeout of any size or type gives true, false or nothing; only false goes on.
[ "$(jq -r '(.tool_input.timeout // 0) >= 7200000' <<< "$input" 2> /dev/null)" = false ] || exit 0
# Each `mix test` that a space, a shell operator, a quote or the line end follows, with the words
# after it up to a shell operator or the line end, once each backslash-newline is joined; a quote
# ends the match only right after `test`. A match holding no `/` or `.exs`, counting the
# character before `mix`, has no test path, so `bin/mix test`, `` `mix test` `` and
# `mix test.unchecked` pass.
words='(^|[^[:alnum:]_.-])mix[[:space:]]+test([[:space:]]+[^;&|<>()[:space:]]+)*'
end="([[:space:]]|\$|[;&|<>()'\"])"
full=no
while IFS= read -r run; do
  case $run in */* | *.exs*) ;; *) full=yes ;; esac
done < <(jq -r '.tool_input.command // "" | gsub("\\\\\n"; " ")' <<< "$input" 2> /dev/null |
  grep -Eo "$words$end")
[ "$full" = yes ] || exit 0
echo "A background mix test with no test path needs timeout: 7200000: a partitioned run can" \
  "wait 60 minutes for the host-wide lock, then run, and the call stops at its timeout" \
  "(docs/agents/testing.md)." >&2
exit 2
