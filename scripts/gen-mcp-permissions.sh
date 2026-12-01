#!/usr/bin/env bash
# Generates a Claude Code permissions fragment from a list of MCP tool names.
# Usage: gen-mcp-permissions.sh --inventory FILE --servers a,b,c [--out FILE]
#                               [--check FILE2] [--verbose]
# Input: one full tool name per line (mcp__<server>__<tool>). Only the listed
# servers get rules; everything else keeps the default prompt behaviour.
# Output: {"permissions":{"allow":[...],"ask":[...]}} (default local/mcp-permissions.local.json).
# --check FILE2 compares the in-scope tool names of both lists (exit 1 on drift).
# macOS /bin/bash 3.2 compatible.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
inventory=""
servers=""
out="$root/local/mcp-permissions.local.json"
check=""
verbose=0

usage() {
  echo "Usage: $0 --inventory FILE --servers a,b,c [--out FILE] [--check FILE2] [--verbose]"
}
die() { echo "gen-mcp-permissions: $*" >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --inventory) [ $# -ge 2 ] || die "--inventory needs a value"; inventory="$2"; shift ;;
    --servers) [ $# -ge 2 ] || die "--servers needs a value"; servers="$2"; shift ;;
    --out) [ $# -ge 2 ] || die "--out needs a value"; out="$2"; shift ;;
    --check) [ $# -ge 2 ] || die "--check needs a value"; check="$2"; shift ;;
    --verbose) verbose=1 ;;
    --help | -h) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done

command -v jq >/dev/null 2>&1 || die "jq is required"
[ -n "$inventory" ] || { usage >&2; die "--inventory is required"; }
[ -n "$servers" ] || { usage >&2; die "--servers is required"; }
[ -f "$inventory" ] || die "inventory not found: $inventory"
[ -z "$check" ] || [ -f "$check" ] || die "check file not found: $check"

# in_scope SERVER -> 0 if listed in --servers
in_scope() {
  case ",$servers," in *",$1,"*) return 0 ;; esac
  return 1
}

# names FILE: normalized, sorted, unique in-scope tool names.
names() {
  local line s rest
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(printf '%s' "$line" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    case "$line" in mcp__*__*) ;; *) continue ;; esac
    rest=${line#mcp__}
    s=${rest%%__*}
    if in_scope "$s"; then printf '%s\n' "$line"; fi
  done < "$1" | LC_ALL=C sort -u
}

READ_VERBS=" get list search compare describe find read view show explore generate "
WRITE_VERBS=" create update patch edit delete remove add move assign transition comment reply send post \
merge approve unapprove rebase cancel retry play resolve reopen archive upload react reaction leave \
close mark download trash write set start complete publish run trigger invoke execute \
purge refresh sync reset clear drop truncate revoke grant invite kick ban enable disable restore \
rename import share submit apply deploy kill stop replace upsert insert save "
PREFIXES=" gitlab jira confluence servicedesk slack atlassian "

in_list() { case "$2" in *" $1 "*) return 0 ;; esac; return 1; }

# eval_clause TOKENS...: updates c_write, c_unknown, c_firstread for one clause.
# The leftmost verb decides. A write verb anywhere-leftmost means ask. A read verb
# counts only at the clause start (after at most one known service prefix).
eval_clause() {
  local i=0 kind="" pos=0 tok
  [ $# -gt 0 ] || return 0
  c_clauses=$((c_clauses + 1))
  local first_clause=0
  [ "$c_clauses" -eq 1 ] && first_clause=1
  local tok0="$1"
  for tok in "$@"; do
    if in_list "$tok" "$READ_VERBS"; then kind=R; pos=$i; break; fi
    if in_list "$tok" "$WRITE_VERBS"; then kind=W; pos=$i; break; fi
    i=$((i + 1))
  done
  case "$kind" in
    W) c_write=1 ;;
    R)
      if [ "$pos" -eq 0 ] || { [ "$pos" -eq 1 ] && in_list "$tok0" "$PREFIXES"; }; then
        [ "$first_clause" -eq 1 ] && c_firstread=1
      else
        c_unknown=1
      fi
      ;;
  esac
}

# classify TOOL -> ask | allow | none
# Sensitive names force ask. Otherwise clauses (split on and/or) are judged by
# their leftmost verb: any write clause asks; allow needs a leading read verb in
# the first clause and no unclear clause; anything else gets no rule.
classify() {
  local t tok cur="" word
  t=$(printf '%s' "$1" | tr '[:upper:]-' '[:lower:]_')
  case "$t" in
    *secret* | *token* | *credential* | *variables* | *password* | *passwd* | *cookie* | *bearer* | *session* | *connection*)
      echo ask; return ;;
  esac
  for tok in $(printf '%s' "$t" | tr '_' ' '); do
    case "$tok" in profile* | key | keys | env | envs) echo ask; return ;; esac
  done
  c_write=0 c_unknown=0 c_firstread=0 c_clauses=0
  for word in $(printf '%s' "$t" | tr '_' ' ') END; do
    case "$word" in
      and | or | END)
        # shellcheck disable=SC2086 # cur is a deliberate word list
        eval_clause $cur
        cur=""
        ;;
      *) cur="$cur $word" ;;
    esac
  done
  if [ "$c_write" -eq 1 ]; then echo ask
  elif [ "$c_firstread" -eq 1 ] && [ "$c_unknown" -eq 0 ]; then echo allow
  else echo none; fi
}

inv_names=$(mktemp "${TMPDIR:-/tmp}/gen-mcp.XXXXXX")
chk_names=""
trap 'rm -f "$inv_names" "$chk_names"' EXIT
names "$inventory" > "$inv_names"

# ------------------------------------------------------------------ check
if [ -n "$check" ]; then
  chk_names=$(mktemp "${TMPDIR:-/tmp}/gen-mcp.XXXXXX")
  names "$check" > "$chk_names"
  added=$(LC_ALL=C comm -13 "$inv_names" "$chk_names")
  removed=$(LC_ALL=C comm -23 "$inv_names" "$chk_names")
  if [ -z "$added" ] && [ -z "$removed" ]; then
    echo "inventory matches ($(wc -l < "$inv_names" | tr -d ' ') in-scope tools)"
    exit 0
  fi
  [ -z "$added" ] || printf '%s\n' "$added" | sed 's/^/added: /'
  [ -z "$removed" ] || printf '%s\n' "$removed" | sed 's/^/removed: /'
  exit 1
fi

# --------------------------------------------------------------- generate
allow_f=$(mktemp "${TMPDIR:-/tmp}/gen-mcp.XXXXXX")
ask_f=$(mktemp "${TMPDIR:-/tmp}/gen-mcp.XXXXXX")
trap 'rm -f "$inv_names" "$chk_names" "$allow_f" "$ask_f"' EXIT
unclassified=0
while IFS= read -r name; do
  [ -n "$name" ] || continue
  rest=${name#mcp__}
  tool=${rest#*__}
  case "$(classify "$tool")" in
    ask) echo "$name" >> "$ask_f" ;;
    allow) echo "$name" >> "$allow_f" ;;
    *) echo "unclassified: $name" >&2; unclassified=$((unclassified + 1)) ;;
  esac
done < "$inv_names"

for s in $(printf '%s' "$servers" | tr ',' ' '); do
  grep -q "^mcp__${s}__" "$inv_names" || echo "warning: no tools found for listed server '$s'" >&2
done

mkdir -p "$(dirname "$out")"
tmp_out="$out.tmp.$$"
jq -n --rawfile a "$allow_f" --rawfile k "$ask_f" '
  def lines(s): s | split("\n") | map(select(length > 0)) | unique;
  {permissions: {allow: lines($a), ask: lines($k)}}' > "$tmp_out"
mv "$tmp_out" "$out"

n_allow=$(grep -c . "$allow_f" || true)
n_ask=$(grep -c . "$ask_f" || true)
echo "allow=$n_allow ask=$n_ask unclassified=$unclassified out=$out"
if [ "$verbose" -eq 1 ]; then
  sed 's/^/allow: /' "$allow_f"
  sed 's/^/ask: /' "$ask_f"
fi
