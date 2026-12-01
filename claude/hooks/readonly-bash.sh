#!/usr/bin/env bash
# PreToolUse hook: read-only Bash for the `reviewer` subagent.
# exit 2 + stderr = block; exit 0 = allow. Default-deny; any ambiguity denies.
#
# Defense in depth: every argument token of every segment (pipe targets too) is
# also checked, lowercased and including the value of --opt=value, against a
# secret-path denylist (.env, keys, keystores, npmrc/pypirc/pgpass, shell
# history, ~/.ssh, ~/.aws, ~/.docker, gh/glab config, credentials, tfstate,
# ...). Tokens with `*` are refused unless they are only `*.ext` or `dir/*`
# (and `[` `?` always), so a glob cannot expand into a denied name. For
# grep/rg the first non-dash argument is the search PATTERN and is exempt from
# the name denylist; recursive grep needs explicit relative paths and rg may
# not use --hidden/-u/--no-ignore. RESIDUAL RISK: this is a guardrail, not a
# boundary. Tilde expansion, symlinks, secrets in files with innocuous names,
# `dir/*` expanding to a secret inside dir, or committed history reached via
# git can still leak secrets.
set -u
set -f # no glob expansion while tokenizing

input=$(cat)
cmd=""
if command -v jq >/dev/null 2>&1; then
  cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)
elif command -v python3 >/dev/null 2>&1; then
  cmd=$(printf '%s' "$input" | python3 -I -c 'import sys,json; print(json.load(sys.stdin).get("tool_input",{}).get("command") or "",end="")' 2>/dev/null)
fi

# deny REASON [DETAIL]: explain the real cause, then list what is allowed.
deny() {
  {
    echo "reviewer is read-only: $1${2:+ $2}"
    echo "Allowed: read-only git (diff, log, show, status, blame, rev-parse, ls-files, merge-base, shortlog, describe, cat-file), gh (pr view|diff|list|checks|status, issue view|list, repo view, run view|list), rg, grep, cat, head, tail, ls, wc, stat, pwd, realpath, basename, dirname. One simple command per call, optionally piped only into head, tail, wc, grep, or rg; no ; & || < > \$ ( ) { } quotes, backticks, backslashes, or newlines."
  } >&2
  exit 2
}

[ -n "$cmd" ] || deny "could not read a command from the hook input"

# String validation is not a sandbox: reject every shell metacharacter
# (chaining, redirects, substitution, escapes, newlines) outright so simple
# whitespace tokenizing below is sound. A plain `|` is the one exception; it is
# split out and each segment is validated separately (see below).
# shellcheck disable=SC2016,SC1003
case "$cmd" in
  *[\;\&\<\>\`\$\(\)\{\}\\\'\"]* | *$'\n'* | *$'\r'*)
    deny "compound or redirect syntax is not allowed (found shell metacharacters or quotes); run one simple command per call, optionally piped into head, tail, wc, grep, or rg" ;;
esac
case "$cmd" in
  *'||'*) deny "'||' is not allowed (only a single | into head, tail, wc, grep, rg)" ;;
esac

has_tok() { # has_tok GLOB... : true if any token matches any pattern
  local tok p
  for tok in "${t[@]}"; do
    for p in "$@"; do
      # shellcheck disable=SC2254
      case "$tok" in $p) return 0 ;; esac
    done
  done
  return 1
}

# lower STRING: lowercase without bash 4 features (APFS is case-insensitive,
# so `.ENV` and `.SSH/ID_RSA` name the same files as the lowercase forms).
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# is_secret_name LOWERCASED_TOKEN: true if it names a likely secret path.
is_secret_name() {
  case "$1" in
    .env | */.env | *.env | .env.* | */.env.* | *:.env* | *.pem | *.key | *id_rsa* | *id_ed25519* | *id_ecdsa* | \
      .ssh | .ssh/* | */.ssh | */.ssh/* | .aws | .aws/* | */.aws | */.aws/* | \
      .kube | .kube/* | */.kube | */.kube/* | .gnupg* | */.gnupg* | *.netrc | \
      .npmrc | */.npmrc | .pypirc | */.pypirc | .pgpass | */.pgpass | .claude.json | */.claude.json | \
      *_history | *.p12 | *.pfx | *.jks | *.kdbx | .git/config | */.git/config | \
      .docker/config.json | */.docker/config.json | .config/gh* | */.config/gh* | \
      .config/glab-cli* | */.config/glab-cli* | *credentials* | *.tfstate* | *.tfvars)
      return 0 ;;
  esac
  return 1
}

# glob_ok LOWERCASED_TOKEN: a token containing `*` is accepted only as
# `*.<alnum-ext>` or `<dir>/*` (or `<dir>/*.<ext>`) with no leading dot and an
# extension outside the secret list; anything else could expand to a denied name.
re_globshape='^([a-z0-9_][a-z0-9_.-]*/)*\*(\.[a-z0-9]+)?$'
glob_ok() {
  [ "$1" != '*' ] || return 1
  [[ $1 =~ $re_globshape ]] || return 1
  case "$1" in
    *.pem | *.key | *.p12 | *.pfx | *.jks | *.kdbx | *.tfstate | *.tfvars | *.env) return 1 ;;
  esac
  return 0
}

# secret_args: deny any argument token (index 1+) naming a likely secret path,
# or carrying glob metacharacters that could expand into one. For grep/rg the
# first non-dash argument (or the value of -e) is the PATTERN: it is exempt
# from the name denylist (but not from the glob guard, because the shell would
# expand it before grep sees it).
secret_args() {
  local i=1 tok lt val pat=-1 j
  case "$first" in
    grep | rg)
      j=1
      while [ "$j" -lt "${#t[@]}" ]; do
        case "${t[$j]}" in
          -e | --regexp) pat=$((j + 1)); break ;;
          -f | --file | -[!-]*f) pat=-2; break ;; # patterns come from a file: every positional is a path
          -*) ;;
          *) pat=$j; break ;;
        esac
        j=$((j + 1))
      done
      ;;
  esac
  while [ "$i" -lt "${#t[@]}" ]; do
    tok=${t[$i]}
    lt=$(lower "$tok")
    val=""
    case "$lt" in -*=*) val=${lt#*=} ;; esac
    if [ "$i" -ne "$pat" ]; then
      if is_secret_name "$lt" || { [ -n "$val" ] && is_secret_name "$val"; }; then
        deny "argument '$tok' matches the secret-path denylist (env files, keys, ssh/aws/kube/gnupg/docker/gh config, npmrc, shell history, keystores, credentials, tfstate)."
      fi
    fi
    # Glob guard looks at the value of --opt=value, else at the token itself.
    [ -z "$val" ] && val=$lt
    case "$val" in
      *'['* | *'?'*)
        deny "argument '$tok' contains glob characters [ or ? (they could expand to a denied path)." ;;
      *'*'*)
        glob_ok "$val" || deny "argument '$tok' is a wildcard that could expand to a denied path (only *.ext or dir/* shapes are allowed)." ;;
    esac
    i=$((i + 1))
  done
}

# grep_recursive_check: recursive grep must name explicit, relative paths.
grep_recursive_check() {
  local j=1 tok rec=0 pat=-1 npaths=0 p
  while [ "$j" -lt "${#t[@]}" ]; do
    tok=${t[$j]}
    case "$tok" in
      --recursive | -r | -R | --dereference-recursive) rec=1 ;;
      --directories=recurse) rec=1 ;;
      -d) [ "${t[$((j + 1))]:-}" = "recurse" ] && rec=1 ;;
      --*) ;;
      -[A-Za-z]*) case "$tok" in *[rR]*) rec=1 ;; esac ;;
    esac
    j=$((j + 1))
  done
  [ "$rec" -eq 1 ] || return 0
  j=1
  while [ "$j" -lt "${#t[@]}" ]; do
    tok=${t[$j]}
    case "$tok" in
      -e | --regexp) pat=$((j + 1)) ;;
      -d) j=$((j + 1)) ;; # its value (recurse|read|skip) is not a path
      -f | --file | -[!-]*f) pat=-2 ;;
      -*) ;;
      *)
        if [ "$pat" -eq -1 ]; then
          pat=$j
        elif [ "$j" -ne "$pat" ]; then
          npaths=$((npaths + 1))
          p=$tok
          case "$p" in
            . | ./ | .. | ../* | /* | '~'*) deny "recursive grep over '$p' is not allowed (it can reach secrets); name a specific relative subdirectory or use rg." ;;
          esac
        fi
        ;;
    esac
    j=$((j + 1))
  done
  [ "$npaths" -gt 0 ] || deny "recursive grep with no path searches the whole tree; name a specific relative subdirectory or use rg."
}

flag_deny() { deny "flag not allowed for $first (it can write files or run programs)"; }

# check_segment IDX SEGMENT: validate one simple command. Segment 0 uses the
# full allowlist; later segments (pipe targets) may only be head/tail/wc/grep/rg.
check_segment() {
  local idx=$1
  local -a t
  read -ra t <<<"$2"
  [ "${#t[@]}" -gt 0 ] || deny "empty command around a pipe"
  local first=${t[0]}
  secret_args

  if [ "$idx" -gt 0 ]; then
    case "$first" in
      head | tail | wc | grep | rg) ;;
      *) deny "pipe target not allowed: only head, tail, wc, grep, rg (got '$first')" ;;
    esac
  fi

  case "$first" in
    tail)
      # -f/-F/--follow never terminate; also catch combined short flags (-fn).
      has_tok '-[fF]*' '-[!-]*[fF]*' '--fo*' && flag_deny
      ;;
    ls | cat | head | wc | stat | pwd | realpath | basename | dirname) ;;
    grep) grep_recursive_check ;;
    rg)
      has_tok '--pre*' '--pre-glob*' '--hostname-bin*' '-z' '--search-zip' '-[!-]*z*' && flag_deny
      has_tok '--hidden' '-u*' '--no-ignore*' '-.' '-[!-]*u*' '-[!-]*.*' &&
        deny "rg --hidden/-u/--no-ignore would search ignored and hidden files (where secrets live)"
      ;;
    git)
      # Subcommand must be the 2nd token so global options (-c, -C, --exec-path,
      # ...) that can run programs or redirect config are never accepted.
      case "${t[1]:-}" in
        diff | log | show | status | blame | rev-parse | ls-files | merge-base | shortlog | describe | cat-file) ;;
        *) deny "git '${t[1]:-}' is not allowed (subcommand must come right after git; no -c/-C global options)" ;;
      esac
      has_tok '--output*' '--ext-diff' '--textconv' '-O*' '--open-files-in-pager*' '--ext*' '--te*' '--ou*' '--op*' && flag_deny
      [ "${t[1]}" = "cat-file" ] && has_tok '--filters' '--textconv' && flag_deny
      ;;
    gh)
      case "${t[1]:-} ${t[2]:-}" in
        "pr view" | "pr diff" | "pr list" | "pr checks" | "pr status" | "issue view" | "issue list" | "repo view" | "run view" | "run list") ;;
        *) deny "gh '${t[1]:-} ${t[2]:-}' is not allowed" ;;
      esac
      has_tok '--web' '-w' && flag_deny
      ;;
    *) deny "'$first' is not an allowed read-only command" ;;
  esac
}

# Split on single pipes; a trailing pipe yields no extra field, so catch it.
case "$cmd" in
  *'|') deny "empty command around a pipe" ;;
esac
IFS='|' read -ra segs <<<"$cmd"
[ "${#segs[@]}" -gt 0 ] || deny "could not read a command from the hook input"
for i in "${!segs[@]}"; do
  check_segment "$i" "${segs[$i]}"
done
exit 0
