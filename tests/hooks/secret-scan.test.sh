#!/usr/bin/env bash
# shellcheck disable=SC2016 # literal $ in test inputs is intentional
# Asserts exit codes of claude/hooks/secret-scan.sh (0 = allow, 2 = block) and
# that block messages never echo the secret value.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
hook="$here/../../claude/hooks/secret-scan.sh"
pass=0
fail=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Fake secrets are assembled at runtime so this file holds no scannable literal.
akia="AKIA""ABCDEFGHIJKLMNOP"
ghp="ghp_""abcdefghijklmnopqrstuvwxyz0123456789"
ghpat="github_pat_""abcdefghijklmnopqrstuvwxyz0123"
glpat="glpat-""abcdefghijklmnopqrst"
slack="xoxb-""1234567890-abcdefghij"
awssec="abcdefghijklmnopqrstuvwxyz0123456789ABCD"
pem="-----BEGIN RSA ""PRIVATE KEY-----"

check() { # check EXPECTED_CODE LABEL JSON
  local want=$1 label=$2 json=$3 got
  printf '%s' "$json" | /bin/bash "$hook" >/dev/null 2>&1
  got=$?
  if [ "$got" -eq "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: want $want got $got: $label"
  fi
}

write() { jq -n --arg p "$1" --arg c "$2" '{tool_name:"Write",tool_input:{file_path:$p,content:$c}}'; }
edit() { jq -n --arg p "$1" --arg c "$2" '{tool_name:"Edit",tool_input:{file_path:$p,old_string:"a",new_string:$c}}'; }
multi() { jq -n --arg p "$1" --arg c "$2" '{tool_name:"MultiEdit",tool_input:{file_path:$p,edits:[{old_string:"a",new_string:"ok"},{old_string:"b",new_string:$c}]}}'; }

# Positive: each rule blocks (Write, Edit, MultiEdit shapes).
check 2 "pem" "$(write /r/a.txt "x
$pem")"
check 2 "akia" "$(write /r/a.txt "key = $akia")"
check 2 "asia" "$(write /r/a.txt "key = ASIA""ABCDEFGHIJKLMNOP")"
check 2 "aws secret" "$(write /r/a.txt "aws_secret_access_key = $awssec")"
check 2 "ghp" "$(edit /r/a.txt "t=$ghp")"
check 2 "gho" "$(edit /r/a.txt "t=gho_""abcdefghijklmnopqrstuvwxyz0123456789")"
check 2 "ghs" "$(edit /r/a.txt "t=ghs_""abcdefghijklmnopqrstuvwxyz0123456789")"
check 2 "github_pat" "$(edit /r/a.txt "t=$ghpat")"
check 2 "glpat" "$(multi /r/a.txt "t=$glpat")"
check 2 "slack" "$(multi /r/a.txt "t=$slack")"
check 2 "generic password" "$(write /r/a.py 'password = "hunter2hunter2"')"
check 2 "generic api_key json" "$(write /r/a.json '{"api_key": "abcd1234efgh"}')"
check 2 "generic token colon" "$(write /r/a.yml 'token: abcdefghijkl')"
check 2 "generic secret caps (dotenv-like file)" "$(write /r/.env 'CLIENT_SECRET=abcdefghijkl')"
check 2 "pem in md still blocked" "$(write /r/a.md "$pem")"
check 2 "akia in example still blocked" "$(write /r/a.example "$akia")"
check 2 "tokens in md still blocked" "$(write /r/a.md "$ghp")"

# Negative: benign or skipped.
check 0 "plain code" "$(write /r/a.py 'print("hello")')"
check 0 "empty input" '{"tool_input":{}}'
check 0 "short password" "$(write /r/a.py 'password = "abc"')"
check 0 "placeholder <" "$(write /r/a.py 'password = <your-password-here>')"
check 0 "placeholder \$var" "$(write /r/a.sh 'password=$DB_PASSWORD_VALUE')"
check 0 "placeholder \${var}" "$(write /r/a.sh 'token=${GITHUB_TOKEN_VALUE}')"
check 0 "placeholder changeme" "$(write /r/a.yml 'password: changeme123')"
check 0 "placeholder example" "$(write /r/a.yml 'api_key: example-key-value')"
check 0 "placeholder xxxx" "$(write /r/a.yml 'secret: xxxxxxxxxxxx')"
check 0 "placeholder your_" "$(write /r/a.yml 'token: your_token_here')"
check 0 "env lookup" "$(write /r/a.py 'password = os.environ["DB_PASSWORD"]')"
check 0 "generic skipped in .md" "$(write /r/a.md 'password = "hunter2hunter2"')"
check 0 "generic skipped in .example" "$(write /r/.env.example 'API_KEY=abcd1234efgh5678')"
check 0 "generic skipped in .sample" "$(write /r/a.sample 'token: abcdefghijkl')"
check 0 "generic skipped in .template" "$(write /r/a.template 'secret=abcdefghijkl')"
check 0 "ignore marker pem" "$(write /r/a.txt "$pem  # secret-scan:ignore")"
check 0 "ignore marker akia" "$(write /r/a.txt "$akia secret-scan:ignore")"
check 0 "ignore marker generic" "$(write /r/a.py 'password = "hunter2hunter2" # secret-scan:ignore')"
check 2 "ignore only covers its line" "$(write /r/a.txt "x $akia secret-scan:ignore
y $akia")"

# Message names rule + line and never echoes the value.
msg=$(printf '%s' "$(write /r/a.txt "ok
key = $akia")" | /bin/bash "$hook" 2>&1 >/dev/null)
case "$msg" in *aws-access-key-id*"line 2"*) pass=$((pass + 1)) ;; *) fail=$((fail + 1)); echo "FAIL: message lacks rule/line" ;; esac
case "$msg" in *"$akia"*) fail=$((fail + 1)); echo "FAIL: message echoed the secret" ;; *) pass=$((pass + 1)) ;; esac
msg=$(printf '%s' "$(write /r/a.py 'password = "hunter2hunter2"')" | /bin/bash "$hook" 2>&1 >/dev/null)
case "$msg" in *hunter2*) fail=$((fail + 1)); echo "FAIL: generic message echoed the value" ;; *) pass=$((pass + 1)) ;; esac


# ---- false-positive shapes that must be ALLOWED ----
check 0 "fp call" "$(write /r/a.py 'token = get_token()')"
check 0 "fp secrets.token_hex" "$(write /r/a.py 'secret = secrets.token_hex(32)')"
check 0 "fp var ref" "$(write /r/a.tf 'password = var.db_password')"
check 0 "fp self attr" "$(write /r/a.py 'self.token = token_value')"
check 0 "fp type annotation" "$(write /r/a.py 'token: Optional[str] = None')"
check 0 "fp unquoted in .sh" "$(write /r/a.sh 'CLIENT_SECRET=abcdefghijkl')"
check 0 "fp dotted ident in .env" "$(write /r/.env 'TOKEN=settings.auth.token_value')"
check 0 "fp call in .env" "$(write /r/.env 'TOKEN=load_token_from_vault()')"
check 0 "fp \${} in yaml" "$(write /r/a.yml 'password: ${DB_PASSWORD_VALUE}')"
check 0 "fp {{}} quoted" "$(write /r/a.yml 'password: "{{ db_password_value }}"')"
check 0 "fp <> quoted" "$(write /r/a.py 'password = "<your-password-here>"')"
check 0 "fp XXXX quoted" "$(write /r/a.py 'token = "XXXXXXXXXXXX"')"
check 0 "fp starred quoted" "$(write /r/a.py 'token = "************"')"
check 0 "fp your_ quoted" "$(write /r/a.py 'token = "your_token_here"')"
check 0 "fp SECRET_KEY placeholder" "$(write /r/a.py 'SECRET_KEY = "changeme-please-replace"')"
# Placeholder word inside a real secret must still block.
check 2 "placeholder word inside real secret" "$(write /r/a.py 'password = "Zq8example9Kd2mW7"')"
check 2 "xxxx inside real secret" "$(write /r/a.py 'token = "abxxxxcdefgh1234"')"
check 2 "quoted \$ in value of real secret" "$(write /r/a.py 'password = "pa$$w0rd-real-1"')"
# ---- new patterns ----
check 2 "SECRET_KEY quoted" "$(write /r/settings.py 'SECRET_KEY = "k8s9d7f6g5h4j3k2l1"')"
check 2 "private_key quoted" "$(write /r/a.js "const private_key = 'abcdefgh12345678'")"
check 2 "SECRET_KEY quoted in md" "$(write /r/a.md 'SECRET_KEY = "k8s9d7f6g5h4j3k2l1"')"
check 2 "pgp header" "$(write /r/a.txt "-----BEGIN PGP PRIVATE ""KEY BLOCK-----")"
check 2 "sk_live" "$(write /r/a.txt "k=sk_live_""abcdefghijklmnop")"
check 2 "rk_live" "$(write /r/a.txt "k=rk_live_""abcdefghijklmnop")"
check 2 "google api key" "$(write /r/a.txt "k=AIza""SyA1234567890abcdefghijklmnopqrstuvw")"
check 2 "jwt" "$(write /r/a.txt "t=eyJ""hbGciOiJIUzI1NiJ9.eyJ""zdWIiOiIxMjM0In0.abcDEF123_-xyz")"
check 2 "sk-ant" "$(write /r/a.txt "k=sk-ant-""api03-abcdefghijklmnopqrstuvwx")"
check 2 "NotebookEdit new_source" '{"tool_name":"NotebookEdit","tool_input":{"notebook_path":"/r/n.ipynb","new_source":"k = '"$akia"'"}}'
check 0 "NotebookEdit benign" '{"tool_name":"NotebookEdit","tool_input":{"notebook_path":"/r/n.ipynb","new_source":"print(1)"}}'
check 2 "dotenv unquoted toml-ish" "$(write /r/a.toml 'api_key = abcdefgh12345678')"
check 2 "properties unquoted" "$(write /r/app.properties 'db.password=abcdefgh12345678')"

# ---- fail closed on any jq failure (second extraction fails) ----
check 2 "malformed edits shape fails closed" '{"tool_input":{"file_path":"/r/a.txt","edits":{"a":"x"}}}'
check 2 "garbage input fails closed" 'not json'
msg=$(printf '%s' '{"tool_input":{"file_path":"/r/a.txt","edits":{"a":"x"}}}' | /bin/bash "$hook" 2>&1 >/dev/null)
case "$msg" in *"fail closed"*) pass=$((pass + 1)) ;; *) fail=$((fail + 1)); echo "FAIL: fail-closed message missing" ;; esac

# ---- block message wording ----
msg=$(printf '%s' "$(write /r/a.txt "ok
key = $akia")" | /bin/bash "$hook" 2>&1 >/dev/null)
case "$msg" in *"possible secret detected (rule aws-access-key-id, line 2)"*"ask the user to confirm"*) pass=$((pass + 1)) ;; *) fail=$((fail + 1)); echo "FAIL: message wording: $msg" ;; esac
case "$msg" in *secret-scan:ignore*) fail=$((fail + 1)); echo "FAIL: message advertises the ignore marker" ;; *) pass=$((pass + 1)) ;; esac

# ---- performance sanity: 5000 lines in a couple of seconds (bound is generous) ----
big=$(awk 'BEGIN{for(i=0;i<5000;i++) printf "x%d = compute(%d) # token passed to the secret handler\n", i, i}')
start=$(date +%s)
check 0 "big benign input" "$(write /r/big.py "$big")"
check 2 "big input with a late secret" "$(write /r/big.py "$big
key = $akia")"
elapsed=$(($(date +%s) - start))
if [ "$elapsed" -le 20 ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: 5000-line scan took ${elapsed}s"; fi


# ---- round 2: key names containing credential words ----
check 2 "AWS_BEARER_TOKEN_BEDROCK dotenv" "$(write /r/.env 'AWS_BEARER_TOKEN_BEDROCK=Ab12Cd34Ef56Gh78')"
check 2 "SECRET_KEY dotenv unquoted" "$(write /r/.env.local 'SECRET_KEY=abcdefghijkl')"
check 2 "PRIVATE_KEY dotenv unquoted" "$(write /r/.env 'PRIVATE_KEY=abcdefghijkl')"
check 2 "DB_PASS dotenv unquoted" "$(write /r/a.yml 'DB_PASS: hunter2hunter2')"
check 2 "AWS_SECRET_ACCESS_KEY dotenv" "$(write /r/.env "AWS_SECRET_ACCESS_KEY=$awssec")"
check 2 "auth name in toml" "$(write /r/a.toml 'auth_header = abcdefghij12')"
check 2 "wide quoted name in py" "$(write /r/a.py 'AWS_BEARER_TOKEN_BEDROCK = "Ab12Cd34Ef56Gh78"')"
check 2 "wide quoted db_pass" "$(write /r/a.js 'const DB_PASS = "hunter2hunter2"')"
check 2 "go := quoted" "$(write /r/a.go 'password := "hunter2hunter2"')"
check 2 "go := wide name" "$(write /r/a.go 'dbPassword := "hunter2hunter2"')"
check 0 "wide name not in .sh unquoted" "$(write /r/a.sh 'DB_PASS=abcdefghijkl')"
check 0 "wide name unquoted in .py" "$(write /r/a.py 'db_pass = load_pass_from_vault')"
check 0 "wide: true" "$(write /r/.env 'AUTH_ENABLED=true')"
check 0 "wide: localhost" "$(write /r/.env 'TOKEN_HOST=localhost')"
check 0 "wide: numeric" "$(write /r/.env 'TOKEN_TTL_SECONDS=3600000')"
check 0 "wide: null" "$(write /r/a.yml 'secret_name: null')"
check 0 "wide: placeholder" "$(write /r/.env 'DB_PASS=changeme')"
check 0 "wide: dollar" "$(write /r/.env 'DB_PASS=$DB_PASS_FROM_VAULT')"
check 0 "wide: url" "$(write /r/a.yml 'token_endpoint: https://idp.example.org/oauth/token')"
check 0 "wide: path" "$(write /r/.env 'TOKEN_FILE=/var/run/secrets/token')"
check 0 "wide: author" "$(write /r/a.yml 'author: Alexander-Hamilton')"
check 0 "wide quoted: header name" "$(write /r/a.py 'AUTH_HEADER = "Authorization"')"
check 0 "wide in md" "$(write /r/a.md 'DB_PASS = "hunter2hunter2"')"
# ---- connection URLs with credentials ----
check 2 "postgres url creds" "$(write /r/a.txt 'postgres://app:s3cr3tpw99@db.internal:5432/app')"
check 2 "amqps url creds in md" "$(write /r/a.md 'amqps://user:Zq8w7K2mP@broker.example.org')"
check 0 "url placeholder \${}" "$(write /r/a.txt 'postgres://app:${DB_PASSWORD}@db/app')"
check 0 "url placeholder <>" "$(write /r/a.txt 'postgres://app:<password>@db/app')"
check 0 "url placeholder {{}}" "$(write /r/a.txt 'postgres://app:{{ pw }}@db/app')"
check 0 "url placeholder password" "$(write /r/a.txt 'postgres://app:password@db/app')"
check 0 "url placeholder pass" "$(write /r/a.txt 'postgres://app:pass@db/app')"
check 0 "url placeholder changeme" "$(write /r/a.txt 'postgres://app:changeme@db/app')"
check 0 "url placeholder example" "$(write /r/a.txt 'postgres://app:example@db/app')"
check 0 "url placeholder xxx" "$(write /r/a.txt 'postgres://app:xxxxxx@db/app')"
check 0 "url placeholder ****" "$(write /r/a.txt 'postgres://app:******@db/app')"
check 0 "url without creds" "$(write /r/a.txt 'https://example.org:8443/path')"
# ---- more GitHub token prefixes ----
check 2 "ghu" "$(edit /r/a.txt "t=ghu_""abcdefghijklmnopqrstuvwxyz0123456789")"
check 2 "ghr" "$(edit /r/a.txt "t=ghr_""abcdefghijklmnopqrstuvwxyz0123456789")"
# ---- AWS documentation example key is public ----
check 0 "aws doc example akid" "$(write /r/a.md 'AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE')"
check 0 "aws doc example secret" "$(write /r/a.md 'aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY')"
check 2 "other EXAMPLE-suffixed akid still blocks" "$(write /r/a.md 'k=AKIA''ABCDEFGHIJKLMNOEXAMPLE')"
check 2 "doc key plus a real key on one line" "$(write /r/a.md "AKIAIOSFODNN7EXAMPLE $akia")"
# ---- regex engine error blocks (fail closed) ----
badhook="$tmp/secret-scan-badre.sh"
sed "s|^re_pem=.*|re_pem='('|" "$hook" >"$badhook"
printf '%s' "$(write /r/a.py 'x = -----BEGIN y')" | /bin/bash "$badhook" >"$tmp/o" 2>"$tmp/e"
rc=$?
if [ "$rc" -eq 2 ] && grep -q 'scan error: blocked (fail closed)' "$tmp/e"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: regex error should fail closed (rc=$rc)"; fi

# Fail closed without jq (PATH holds only bash's dir via an empty temp dir).
empty=$(mktemp -d)
nojq_in=$(write /r/a.py 'x=1')
nojq_err=$(PATH="$empty" /bin/bash "$hook" <<<"$nojq_in" 2>&1 >/dev/null)
nojq_code=$?
case "$nojq_err" in *"jq is required"*) nojq_ok=1 ;; *) nojq_ok=0 ;; esac
if [ "$nojq_code" -eq 2 ] && [ "$nojq_ok" -eq 1 ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: no-jq should block with the jq-required message: code=$nojq_code err=$nojq_err"; fi
rmdir "$empty"

echo "passed: $pass failed: $fail"
[ "$fail" -eq 0 ]
