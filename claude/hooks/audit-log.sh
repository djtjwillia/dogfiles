#!/usr/bin/env bash
# PostToolUse hook (all tools): append one JSON line per call to
# ${CLAUDE_AUDIT_DIR:-$HOME/.claude/audit}/YYYY-MM.log with
# {ts, session_id, tool_name, target}. Never logs tool_input contents or tool
# output. target is: file_path/notebook_path for file tools; ONLY the first
# token of the command for Bash (arguments may contain secrets; a leading
# VAR=value is reduced to `VAR=`); empty for mcp__* tools.
# PostToolUse only fires for completed calls: calls denied or blocked by a
# PreToolUse hook (bash-guard, secret-scan, readonly-bash) are NOT logged.
# Always exits 0 and prints nothing; fails open and silent (missing jq,
# unwritable dir, bad input). Dir is created 0700, log file 0600.
umask 077
{
  command -v jq >/dev/null 2>&1 || exit 0
  input=$(cat)
  dir=${CLAUDE_AUDIT_DIR:-$HOME/.claude/audit}
  [ -d "$dir" ] || mkdir -p "$dir" || exit 0
  line=$(printf '%s' "$input" | jq -c --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    (.tool_name // "") as $tn
    | {ts: $ts,
       session_id: (.session_id // ""),
       tool_name: $tn,
       target: (
         if ($tn | startswith("mcp__")) then ""
         elif $tn == "Bash" then
           ((first((.tool_input.command // "") | match("\\S+").string) // "")
            | if contains("=") then (split("=")[0] + "=") else . end)
         else (.tool_input.file_path // .tool_input.notebook_path // "")
         end)}') || exit 0
  [ -n "$line" ] || exit 0
  printf '%s\n' "$line" >>"$dir/$(date -u +%Y-%m).log"
} >/dev/null 2>&1
exit 0
