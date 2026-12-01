#!/usr/bin/env bash
# PreToolUse hook (Edit|Write|MultiEdit|NotebookEdit): block writes that add
# likely secrets. exit 2 + stderr = block; exit 0 = allow.
# Fails CLOSED if jq is missing or any jq extraction fails.
# Guardrail against accidents, not a complete scanner. The message names the
# rule and the line number within the added text; it never echoes the value.
# A human can put `secret-scan:ignore` on a line to suppress it; the block
# message deliberately does not advertise that to the model.
#
# Fixed-shape rules (PEM/PGP key headers, AWS key id/secret, GitHub, GitLab,
# Slack, Stripe, Google API, Anthropic keys, JWT, credentials embedded in
# connection URLs, quoted SECRET_KEY/private_key assignments) always run. The
# AWS documentation example key pair is ignored. Any regex-engine error blocks
# (fail closed). The generic `password|secret|api_key|token`
# assignment rule is skipped for .md/.example/.sample/.template files and fires
# only for a QUOTED string literal (8+ chars), or, in dotenv-like files
# (.env*, *.env, properties, ini, conf, cfg, toml, yaml, yml), an unquoted
# value free of ( ) [ ] $ { } that is not a dotted identifier. A value that is
# entirely a placeholder (<...>, ${...}, {{...}}, your_*, changeme*, example*,
# all x or *) or obvious non-secret (true/false/null/localhost/numeric, URL
# without credentials, plain path) is skipped. Key NAMES merely containing a
# credential word (AWS_BEARER_TOKEN_X, DB_PASS, AUTH_*) are also checked:
# unquoted in dotenv-like files, quoted (with a digit or 24+ chars) elsewhere.
set -u

input=$(cat)

if ! command -v jq >/dev/null 2>&1; then
  echo "secret-scan: jq is required but not installed, so this write is blocked (fail closed). Install jq (brew install jq) and retry." >&2
  exit 2
fi

failclosed() {
  echo "secret-scan: could not parse hook input with jq, so this write is blocked (fail closed)." >&2
  exit 2
}

path=$(printf '%s' "$input" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty' 2>/dev/null) || failclosed
text=$(printf '%s' "$input" | jq -r '[.tool_input.content, .tool_input.new_string, (.tool_input.edits[]?.new_string), .tool_input.new_source] | map(select(type == "string")) | join("\n")' 2>/dev/null) || failclosed
[ -n "$text" ] || exit 0

generic=1
dotenv=0
base=${path##*/}
case "$base" in
  *.md | *.example | *.sample | *.template) generic=0 ;;
  .env* | *.env | *.properties | *.ini | *.conf | *.cfg | *.toml | *.yaml | *.yml) dotenv=1 ;;
esac

# ci WORD: bracket-class spelling of WORD for case-insensitive matching
# (nocasematch is unreliable across bash versions).
lower=abcdefghijklmnopqrstuvwxyz
upper=ABCDEFGHIJKLMNOPQRSTUVWXYZ
ci() {
  local w=$1 o="" k=0 c pre
  while [ "$k" -lt "${#w}" ]; do
    c=${w:$k:1}
    case "$c" in
      [a-z])
        pre=${lower%%"$c"*}
        o="${o}[${c}${upper:${#pre}:1}]"
        ;;
      *) o="$o$c" ;;
    esac
    k=$((k + 1))
  done
  printf '%s' "$o"
}

# Regexes live in variables (bash 3.2 =~ needs them unquoted).
re_pem='-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----'
re_pgp='-----BEGIN PGP PRIVATE KEY BLOCK-----'
re_akia='(AKIA|ASIA)[A-Z0-9]{16}'
re_awssecret="$(ci aws_secret_access_key)['\"]?[[:space:]]*[:=][[:space:]]*['\"]?[A-Za-z0-9/+=]{40}"
re_github='(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})'
re_gitlab='glpat-[A-Za-z0-9_-]{20,}'
re_slack='xox[baprs]-[A-Za-z0-9-]{10,}'
re_stripe='[sr]k_live_[A-Za-z0-9]{8,}'
re_google='AIza[0-9A-Za-z_-]{35}'
re_jwt='eyJ[A-Za-z0-9_-]{5,}\.eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]+'
re_anthropic='sk-ant-[A-Za-z0-9_-]{20,}'
re_credurl='[A-Za-z][A-Za-z0-9+.-]*://[^/[:space:]:@]+:([^/[:space:]@]{3,})@'
sep='(:=|[:=])'
re_namedkey="($(ci secret_key)|$(ci private_key))['\"]?[[:space:]]*${sep}[[:space:]]*['\"]([^'\"]{8,})['\"]"
kw="($(ci password)|$(ci passwd)|$(ci secret)|$(ci api)[_-]?$(ci key)|$(ci token))"
re_gen_quoted="${kw}['\"]?[[:space:]]*${sep}[[:space:]]*['\"]([^'\"]{8,})['\"]"
re_gen_bare="${kw}['\"]?[[:space:]]*${sep}[[:space:]]*([^[:space:]'\"]{8,})"
# Key NAMES that merely contain a credential word (AWS_BEARER_TOKEN_X, DB_PASS).
kwn="($(ci secret)|$(ci private)|$(ci pass)|$(ci pwd)|$(ci bearer)|$(ci token)|$(ci api_?key)|$(ci access_?key)|$(ci credential)|$(ci auth))"
namech='[A-Za-z0-9_.-]*'
re_wide_quoted="(${namech}${kwn}${namech})['\"]?[[:space:]]*${sep}[[:space:]]*['\"]([^'\"]{8,})['\"]"
re_wide_bare="(${namech}${kwn}${namech})['\"]?[[:space:]]*${sep}[[:space:]]*([^[:space:]'\"]{8,})"
re_dotted='^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)+$'
doc_akia='AKIAIOSFODNN7EXAMPLE'
doc_aws_secret='wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY'

# Cheap prefilter so large inputs only pay for the per-line regexes on lines
# that could possibly match.
prefilter='-----BEGIN|AKIA|ASIA|gh[pousr]_|github_pat_|glpat-|xox[baprs]-|[sr]k_live_|AIza|eyJ|sk-ant-|aws_secret|secret|token|pass|pwd|bearer|api_?key|access_?key|credential|auth|private|://'

scanerror() {
  echo "secret-scan: scan error: blocked (fail closed)" >&2
  exit 2
}

# rx LINE REGEX: [[ =~ ]] that treats a regex-engine error (status 2) as a block.
rx() {
  [[ $1 =~ $2 ]]
  local rc=$?
  [ "$rc" -ne 2 ] || scanerror
  return $rc
}

lastmatch() { printf '%s' "${BASH_REMATCH[$((${#BASH_REMATCH[@]} - 1))]}"; }

# is_nonsecret VALUE: true when the WHOLE value is a placeholder shape or an
# obvious non-secret (boolean, null, localhost, numeric, URL without
# credentials, plain file path).
# shellcheck disable=SC2016 # literal $ in patterns
is_nonsecret() {
  local v
  v=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$v" in
    '<'*'>' | '${'*'}' | '{{'*'}}' | '$'* | your_* | your-* | changeme* | example*) return 0 ;;
    true | false | yes | no | on | off | null | nil | none | localhost) return 0 ;;
  esac
  rx "$v" '^[x*]+$' && return 0
  rx "$v" '^[0-9.]+$' && return 0
  rx "$v" '^https?://[^@]*$' && return 0
  rx "$v" '^(\.{0,2}|~)/[a-z0-9_./-]*$' && return 0
  return 1
}

# value_flaggable VALUE KIND(bare|quoted): true if VALUE looks like a real secret.
value_flaggable() {
  local v=$1
  is_nonsecret "$v" && return 1
  if [ "$2" = bare ]; then
    case "$v" in
      *'('* | *')'* | *'['* | *']'* | *'$'* | *'{'* | *'}'*) return 1 ;;
    esac
    rx "$v" "$re_dotted" && return 1
  fi
  return 0
}

# wide_name_ok NAME: the key name contains a credential word (ignoring "author").
wide_name_ok() {
  local nm
  nm=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  nm=${nm//author/}
  case "$nm" in
    *secret* | *private* | *pass* | *pwd* | *bearer* | *token* | *api_key* | *apikey* | *access_key* | *accesskey* | *credential* | *auth*) return 0 ;;
  esac
  return 1
}

# credurl_placeholder PASSWORD
# shellcheck disable=SC2016
credurl_placeholder() {
  local v
  v=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$v" in
    '${'*'}' | '<'*'>' | '{{'*'}}' | '$'* | password | pass | changeme* | example* | xxx* | '***'*) return 0 ;;
  esac
  return 1
}

cands=$(printf '%s\n' "$text" | LC_ALL=C grep -naiE -e "$prefilter")
case $? in
  0) ;;
  1) exit 0 ;;
  *) failclosed ;;
esac

hits=""
while IFS= read -r cl; do
  n=${cl%%:*}
  line=${cl#*:}
  case "$line" in *secret-scan:ignore*) continue ;; esac
  rule=""
  # AWS documentation example credentials are public; ignore exactly those.
  sline=${line//$doc_akia/}
  sline=${sline//$doc_aws_secret/}
  if rx "$line" "$re_pem"; then
    rule="private-key-header"
  elif rx "$line" "$re_pgp"; then
    rule="pgp-private-key-header"
  elif rx "$sline" "$re_akia"; then
    rule="aws-access-key-id"
  elif rx "$sline" "$re_awssecret"; then
    rule="aws-secret-access-key"
  elif rx "$line" "$re_github"; then
    rule="github-token"
  elif rx "$line" "$re_gitlab"; then
    rule="gitlab-pat"
  elif rx "$line" "$re_slack"; then
    rule="slack-token"
  elif rx "$line" "$re_stripe"; then
    rule="stripe-live-key"
  elif rx "$line" "$re_google"; then
    rule="google-api-key"
  elif rx "$line" "$re_jwt"; then
    rule="jwt"
  elif rx "$line" "$re_anthropic"; then
    rule="anthropic-api-key"
  fi
  if [ -z "$rule" ] && rx "$line" "$re_credurl"; then
    credurl_placeholder "$(lastmatch)" || rule="credential-in-url"
  fi
  if [ -z "$rule" ] && rx "$line" "$re_namedkey"; then
    value_flaggable "$(lastmatch)" quoted && rule="secret-key-assignment"
  fi
  if [ -z "$rule" ] && [ "$generic" -eq 1 ]; then
    if rx "$line" "$re_gen_quoted"; then
      value_flaggable "$(lastmatch)" quoted && rule="hardcoded-credential-assignment"
    fi
    if [ -z "$rule" ] && [ "$dotenv" -eq 1 ] && rx "$line" "$re_gen_bare"; then
      value_flaggable "$(lastmatch)" bare && rule="hardcoded-credential-assignment"
    fi
    if [ -z "$rule" ] && rx "$line" "$re_wide_quoted"; then
      val=$(lastmatch)
      nm=${BASH_REMATCH[1]}
      # Quoted values under a merely-contains-a-credential-word name need a
      # digit or real length, so "Authorization" and the like pass.
      if wide_name_ok "$nm" && { rx "$val" '[0-9]' || [ "${#val}" -ge 24 ]; } && value_flaggable "$val" quoted; then
        rule="hardcoded-credential-assignment"
      fi
    fi
    if [ -z "$rule" ] && [ "$dotenv" -eq 1 ] && rx "$line" "$re_wide_bare"; then
      val=$(lastmatch)
      nm=${BASH_REMATCH[1]}
      if wide_name_ok "$nm" && value_flaggable "$val" bare; then
        rule="hardcoded-credential-assignment"
      fi
    fi
  fi
  [ -z "$rule" ] || hits="${hits}possible secret detected (rule $rule, line $n); if this is a false positive, ask the user to confirm
"
done <<<"$cands"

if [ -n "$hits" ]; then
  {
    echo "secret-scan: blocked (value not shown):"
    printf '%s' "$hits"
    echo "Use an environment variable or secret manager instead."
  } >&2
  exit 2
fi
exit 0
