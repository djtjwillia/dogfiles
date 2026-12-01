#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2012,SC2181 # A && ok || bad is intentional; ok never fails
# Asserts claude/hooks/audit-log.sh: valid JSON lines, 0700/0600 perms, no
# Bash arguments or tool contents logged, silent, always exit 0.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
hook="$here/../../claude/hooks/audit-log.sh"
pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CLAUDE_AUDIT_DIR="$tmp/audit"

fake="sk_live_""FAKESECRETVALUE123"
run() { out=$(printf '%s' "$1" | /bin/bash "$hook" 2>&1); code=$?; }

run "$(jq -n --arg c "AWS_KEY=$fake curl -H $fake https://x.example" '{session_id:"s1",tool_name:"Bash",tool_input:{command:$c}}')"
[ "$code" -eq 0 ] && [ -z "$out" ] && ok || bad "bash call: code=$code out=$out"
run '{"session_id":"s1","tool_name":"Edit","tool_input":{"file_path":"/r/a.txt","old_string":"SECRETOLD","new_string":"SECRETNEW"}}'
[ "$code" -eq 0 ] && [ -z "$out" ] && ok || bad "edit call"
run '{"session_id":"s1","tool_name":"NotebookEdit","tool_input":{"notebook_path":"/r/n.ipynb","new_source":"SECRETNB"}}'
[ "$code" -eq 0 ] && [ -z "$out" ] && ok || bad "notebook call"
run '{"session_id":"s1","tool_name":"mcp__srv__do","tool_input":{"file_path":"/r/leak.txt","q":"SECRETMCP"}}'
[ "$code" -eq 0 ] && [ -z "$out" ] && ok || bad "mcp call"
run '{"session_id":"s2","tool_name":"Bash","tool_input":{"command":"  git push --force origin main"},"tool_response":"TOOLOUTPUT"}'
[ "$code" -eq 0 ] && [ -z "$out" ] && ok || bad "bash call 2"
run 'not json at all'
[ "$code" -eq 0 ] && [ -z "$out" ] && ok || bad "garbage input: code=$code out=$out"

log=$(ls "$CLAUDE_AUDIT_DIR"/*.log 2>/dev/null | head -1)
[ -n "$log" ] && ok || bad "no log file created"
[ "$(wc -l <"$log" | tr -d ' ')" = "5" ] && ok || bad "expected 5 lines"
jq -e . "$log" >/dev/null 2>&1 && ok || bad "log is not valid JSON lines"
[ "$(jq -c 'keys' "$log" | sort -u)" = '["session_id","target","tool_name","ts"]' ] && ok || bad "unexpected keys"
jq -e -s 'length > 0 and all(.[]; .ts | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))' "$log" >/dev/null && ok || bad "ts not UTC ISO8601"
case "$(basename "$log")" in [0-9][0-9][0-9][0-9]-[0-9][0-9].log) ok ;; *) bad "log name" ;; esac

grep -q "$fake" "$log" && bad "Bash args leaked into log" || ok
grep -qE 'SECRET(OLD|NEW|NB|MCP)|TOOLOUTPUT|leak.txt|force|origin' "$log" && bad "tool_input/output leaked" || ok
[ "$(jq -r 'select(.tool_name=="Bash") | .target' "$log" | head -1)" = "AWS_KEY=" ] && ok || bad "env-prefix not reduced"
[ "$(jq -r 'select(.tool_name=="Bash" and .session_id=="s2") | .target' "$log")" = "git" ] && ok || bad "bash target not first token"
[ "$(jq -r 'select(.tool_name=="Edit") | .target' "$log")" = "/r/a.txt" ] && ok || bad "edit target"
[ "$(jq -r 'select(.tool_name=="NotebookEdit") | .target' "$log")" = "/r/n.ipynb" ] && ok || bad "notebook target"
[ "$(jq -r 'select(.tool_name|startswith("mcp__")) | .target' "$log")" = "" ] && ok || bad "mcp target not empty"

perm() { stat -f '%Lp' "$1" 2>/dev/null || stat -c '%a' "$1"; }
[ "$(perm "$CLAUDE_AUDIT_DIR")" = "700" ] && ok || bad "dir perms $(perm "$CLAUDE_AUDIT_DIR")"
[ "$(perm "$log")" = "600" ] && ok || bad "file perms $(perm "$log")"

# Unwritable dir: still exit 0, silent.
CLAUDE_AUDIT_DIR=/dev/null/nope run '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"ls"}}'
[ "$code" -eq 0 ] && [ -z "$out" ] && ok || bad "unwritable dir: code=$code out=$out"
mkdir -p "$tmp/ro" && chmod 500 "$tmp/ro"
CLAUDE_AUDIT_DIR="$tmp/ro" run '{"session_id":"s","tool_name":"Bash","tool_input":{"command":"ls"}}'
[ "$code" -eq 0 ] && [ -z "$out" ] && ok || bad "read-only dir: code=$code out=$out"
chmod 700 "$tmp/ro"

# No jq: silent exit 0, nothing on stderr/stdout, nothing written.
empty=$(mktemp -d)
nojq_out=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls"}}' | CLAUDE_AUDIT_DIR="$tmp/nojq" PATH="$empty" /bin/bash "$hook" 2>&1)
nojq_code=$?
[ "$nojq_code" -eq 0 ] && [ -z "$nojq_out" ] && [ ! -e "$tmp/nojq" ] && ok || bad "no-jq should exit 0 silently without writing: code=$nojq_code out=$nojq_out"
rmdir "$empty"

echo "passed: $pass failed: $fail"
[ "$fail" -eq 0 ]
