#!/usr/bin/env bash
# Cinder PreToolUse hook on Bash, wired in the tracked .claude/settings.json.
#
# A partitioned `mix test` waits up to 60 minutes for the host-wide lock, then runs, and a
# background Bash call stops at its `timeout` (docs/agents/testing.md, "timeout: 7200000"). A
# foreground call moves to the background at its timeout, 600000 at most, and there stops at
# the 1800000 default. On #913 a run cut off at 600000, on #1959 one at 1800000, and on #1839
# a foreground one at 1800000, each cost a rerun. This hook refuses a foreground call, or a
# background call with a timeout under 7200000, whose command spells `mix test` with no test
# path, as read below, and says why on stderr with exit 2, which Claude Code reads as a refusal.
# Literal search patterns and text in Markdown briefs can pass as described below.
# Other quoted mentions can still trigger a refusal, as can the one-process forms with no path
# (`CINDER_TEST_PARTITIONS=1`, `--failed`), for which 7200000 costs nothing.
# Missing jq lets the call through.
command -v jq > /dev/null 2>&1 || exit 0
input=$(cat)
# A foreground call goes on whatever its timeout. A background one goes on only below 7200000;
# jq compares, so a timeout of any size or type gives true, false or nothing, and only false
# goes on.
if [ "$(jq -r '.tool_input.run_in_background // false' <<< "$input" 2> /dev/null)" = true ]; then
  [ "$(jq -r '(.tool_input.timeout // 0) >= 7200000' <<< "$input" 2> /dev/null)" = false ] || exit 0
fi
# shfmt gives byte offsets in the original command. Skip one quoted literal after
# rg, grep or pgrep and the flags in blank_search. Only skip Markdown text in
# simple batches of assignments, cat and wc with no pipelines or command
# substitutions. Require bare cat > path.md <<EOF with those two redirects in
# that order and no explicit descriptors. The path can end in .md or .md followed
# by a closing quote. On a parser or tool failure, scan the original text.
without_literals() {
  python3 -I -c '
import json
import subprocess
import sys

source = bytearray(sys.stdin.buffer.read())
tree = json.loads(subprocess.check_output(["shfmt", "-ln", "bash", "--to-json"], input=source))

def raw(node):
    return bytes(source[node["Pos"]["Offset"]:node["End"]["Offset"]])

def blank(node):
    start, end = node["Pos"]["Offset"], node["End"]["Offset"]
    source[start:end] = b" " * (end - start)

def blank_search(args):
    for arg in args:
        if raw(arg) in (b"-n", b"-F", b"-af", b"-f", b"-e", b"--regexp", b"--"):
            continue
        parts = arg["Parts"]
        if len(parts) == 1 and (parts[0]["Type"] == "SglQuoted" or
                (parts[0]["Type"] == "DblQuoted" and
                 all(p["Type"] == "Lit" for p in parts[0].get("Parts", [])))):
            blank(arg)
        break

def blank_brief(redirs):
    if len(redirs) != 2 or any(r.get("N") for r in redirs):
        return
    output, body = redirs
    if output["Op"] != ">" or body["Op"] != "<<":
        return
    target = raw(output["Word"])
    if target.endswith((b".md", b".md\x22", b".md\x27")):
        for part in body.get("Hdoc", {}).get("Parts", []):
            if part["Type"] == "Lit":
                blank(part)

def nodes(value):
    if isinstance(value, list):
        for child in value:
            yield from nodes(child)
    elif isinstance(value, dict):
        yield value
        for child in value.values():
            yield from nodes(child)

# A later shell command could execute the file. Check the entire input before
# masking any brief, including commands nested in arguments or redirects.
def brief_batch():
    for node in nodes(tree):
        kind = node.get("Type")
        if kind == "CallExpr":
            args = node.get("Args", [])
            if args and raw(args[0]) not in (b"cat", b"wc"):
                return False
        elif kind == "BinaryCmd":
            if node["Op"] not in ("&&", "||"):
                return False
        elif kind not in (None, "File", "Lit", "SglQuoted", "DblQuoted", "ParamExp"):
            return False
    return True

briefs = brief_batch()
for node in nodes(tree):
    cmd = node.get("Cmd", {})
    if cmd.get("Type") == "CallExpr":
        args = cmd.get("Args", [])
        if args and raw(args[0]) in (b"rg", b"grep", b"pgrep"):
            blank_search(args[1:])
        if briefs and len(args) == 1 and raw(args[0]) == b"cat":
            blank_brief(node.get("Redirs", []))

sys.stdout.buffer.write(source)
'
}

command_text=$(jq -r '.tool_input.command // ""' <<< "$input" 2> /dev/null)
if [[ $command_text == *mix*test* ]] &&
  command -v shfmt > /dev/null && command -v python3 > /dev/null; then
  if filtered=$(without_literals <<< "$command_text" 2> /dev/null); then
    command_text=$filtered
  fi
fi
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
done < <(jq -Rrs 'gsub("\\\\\n"; " ")' <<< "$command_text" 2> /dev/null |
  grep -Eo "$words$end")
[ "$full" = yes ] || exit 0
echo "A mix test with no test path needs run_in_background and timeout: 7200000: a partitioned" \
  "run can wait 60 minutes for the host-wide lock, then run, and a background call stops at its" \
  "timeout (docs/agents/testing.md). For text that only mentions it, such as a commit message," \
  "put the text in a file (git commit -F <file>)." >&2
exit 2
