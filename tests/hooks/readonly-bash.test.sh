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
  mkjson "$cmd" | /bin/bash "$hook" >/dev/null 2>&1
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
  'cat src/main.rs'
  'cat docs/environment.md'
  'rg -n foo claude'
  'git diff -- *.md'
  'ls -la'
  'git show HEAD:README.md'
  'git diff | grep ~/.aws'
  'rg credentials src/'
  'grep -rn id_rsa claude'
  'grep -r foo claude tests'
  'grep foo README.md'
  'rg -n token claude'
  'rg -e credentials claude'
  'cat *.md'
  'cat src/*'
  'ls docs/*.md'
  'git diff -- src/*.py'
  'rg --glob=*.md foo'
  'rg --max-count=3 foo claude'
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
  'cat .env'
  'cat ~/.ssh/id_rsa'
  'ls ~/.aws'
  'cat server.pem'
  'git show HEAD:.env'
  'cat .e*'
  'cat ../.ssh/x'
  'grep -r foo ~/.aws'
  'cat config/.env.local'
  'cat prod.env'
  'cat tls.key'
  'cat id_ed25519'
  'cat ~/.kube/config'
  'cat ~/.gnupg/pubring.kbx'
  'cat ~/.netrc'
  'cat ~/.docker/config.json'
  'cat ~/.config/gh/hosts.yml'
  'cat aws/credentials'
  'cat terraform.tfstate'
  'cat terraform.tfstate.backup'
  'cat prod.tfvars'
  'cat .ssh/config'
  'cat [.]env'
  'cat .en?'
  'git diff | grep .e*'
  'cat /etc/*'
  'cat src/../*'
  'cat ~/*'
  'cat .ENV'
  'cat .SSH/ID_RSA'
  'cat ~/.SSH/ID_RSA'
  'cat CREDENTIALS'
  'cat AWS/Credentials'
  'cat --file=.env.local'
  'git diff --output=.env'
  'rg foo --ignore-file=.env'
  'cat .npmrc'
  'cat ~/.npmrc'
  'cat .pypirc'
  'cat ~/.pgpass'
  'cat ~/.claude.json'
  'cat .claude.json'
  'cat ~/.zsh_history'
  'cat .bash_history'
  'cat store.p12'
  'cat store.pfx'
  'cat keystore.jks'
  'cat db.kdbx'
  'cat id_ecdsa'
  'cat .git/config'
  'cat repo/.git/config'
  'cat .docker/config.json'
  'cat .config/gh/hosts.yml'
  'cat .config/glab-cli/config.yml'
  'cat /home/u/.config/glab-cli/config.yml'
  'cat *.p*'
  'cat *.k*'
  'cat *credential*'
  'cat *.t*'
  'cat *.pem'
  'cat *.p12'
  'cat *.tfstate'
  'cat *.env'
  'cat *'
  'cat src/*.k*'
  'cat --file=*.p*'
  'rg --hidden foo'
  'rg -u foo'
  'rg -uu foo'
  'rg -uuu foo'
  'rg --no-ignore foo'
  'rg --no-ignore-vcs foo'
  'rg -nu foo claude'
  'rg -. foo'
  'grep -r foo'
  'grep -rn foo'
  'grep -R foo .'
  'grep -r foo ./'
  'grep -r foo ..'
  'grep -r foo /etc'
  'grep -r foo ~'
  'grep --recursive foo'
  'grep -rn foo ~/src'
  'grep -d recurse foo'
  'grep -rf .env x claude'
  'git diff | grep -r foo'
)

for c in "${allow[@]}"; do check 0 "$c"; done
for c in "${deny[@]}"; do check 2 "$c"; done

echo "passed: $pass failed: $fail"
[ "$fail" -eq 0 ]
