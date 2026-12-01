#!/usr/bin/env bash
# Asserts exit codes of claude/hooks/readonly-bash.sh (0 = allow, 2 = block).
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
hook="$here/../../claude/hooks/readonly-bash.sh"
pass=0
fail=0

mkjson() {
  if command -v jq >/dev/null 2>&1; then
    jq -n --arg c "$1" '{tool_input:{command:$c}}'
  else
    python3 -I -c 'import sys,json; print(json.dumps({"tool_input":{"command":sys.argv[1]}}))' "$1"
  fi
}

check() { # check EXPECTED_CODE COMMAND
  local want=$1 cmd=$2 got
  mkjson "$cmd" | bash "$hook" >/dev/null 2>&1
  got=$?
  if [ "$got" -eq "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: want $want got $got: $cmd"
  fi
}

# shellcheck disable=SC2016 # literal $ in test commands is intentional
allow=(
  'git diff main'
  'rg foo'
  'gh pr view 1'
  'git diff | head -50'
  'git log --oneline | wc -l'
  'rg foo | grep bar | tail -5'
  'git log --oneline'
  'git diff --stat'
  'git diff --name-only'
  'git diff --exit-code'
)
# shellcheck disable=SC2016
deny=(
  'git diff | sh'
  'git diff | xargs rm'
  'git diff | tee x'
  'git diff | sed s/a/b/'
  'git diff | head > out'
  'git diff || rm x'
  'git diff |& head'
  'rm -rf x'
  'cat a > b'
  'git log; rm x'
  'git diff $(rm x)'
  'git -c core.pager=x log'
  'git diff --output=/tmp/x'
  'git log --ext-diff'
  'gh api -X POST /x'
  'echo hi | head'
  'git diff | head $(rm x)'
  'rg "--pre=rm" x'
  "rg '--pre' sh x"
  'git diff "--output=/tmp/x"'
  "gh pr view 1 '--web'"
  'git diff --ext-d'
  'tail -f x'
  'rg -z foo'
  'git diff -- "a b"'
  "git diff -- 'a b'"
  'tail -fn 5 x'
  'tail --follow x'
  'rg --search-zip foo'
)

for c in "${allow[@]}"; do check 0 "$c"; done
for c in "${deny[@]}"; do check 2 "$c"; done

echo "passed: $pass failed: $fail"
[ "$fail" -eq 0 ]
