#!/usr/bin/env bash
# PreToolUse hook (Bash): regex/token guardrail against destructive accidents.
#   exit 2 + stderr      = deny
#   exit 0 + ask JSON    = ask the user to confirm
#   exit 0, no output    = allow
# Fails CLOSED if jq is missing or the input is not parseable.
#
# NOT A SANDBOX. It tokenizes the command text (quote-aware, heredoc-aware),
# finds each simple command after shell keywords (then do else { ! ...),
# wrappers (sudo env xargs timeout nice command ...) and VAR=val prefixes, and
# re-scans the script argument of `sh|bash|zsh -c` and `eval`. Text inside
# quotes or heredoc bodies is data, not commands (except -c/eval arguments and
# heredocs fed to a shell). Commands over 50000 bytes are not parsed (ask).
# RESIDUAL RISK, all of which can bypass it:
#   - variable indirection (`r=rm; $r -rf ~`) and shell aliases or functions
#   - other interpreters and remote shells (`python -c`, `perl -e`, `ssh host
#     '...'`, `su -c`), scripts or Makefiles on disk
#   - `$'..'` escapes and command substitution inside double quotes
#     (`echo "$(rm -rf ~)"`); nested quotes inside "$(...)" can also confuse the
#     quote tracking, as can an unbalanced quote inside a heredoc in "$(...)"
#   - anything else a shell can express. It catches common foot-guns and
#     nudges toward confirmation.
# shellcheck disable=SC2004,SC2016 # `$(` is matched as text; W[$nw] style matches the repo
set -u
set -f # no glob expansion while tokenizing

input=$(cat)

if ! command -v jq >/dev/null 2>&1; then
  echo "bash-guard: jq is required but not installed, so this command is blocked (fail closed). Install jq (brew install jq) and retry." >&2
  exit 2
fi

cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null) || {
  echo "bash-guard: could not parse hook input as JSON, so this command is blocked (fail closed)." >&2
  exit 2
}
[ -n "$cmd" ] || exit 0

# Pure-bash tokenizing is O(n) per char; do not try to parse huge commands.
if [ "${#cmd}" -gt 50000 ]; then
  jq -n --arg r "bash-guard: command too large to inspect" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}'
  exit 0
fi

deny() {
  echo "bash-guard: blocked: $1" >&2
  exit 2
}

ask_reason=""
ask() { [ -n "$ask_reason" ] || ask_reason=$1; }

re_assign='^[A-Za-z_][A-Za-z0-9_]*[+]?='
# shellcheck disable=SC2016 # literal $( and backtick are matched as text
re_dl_subst='(^|[;&|])[[:space:]]*(\$\(|`)[[:space:]]*(curl|wget)([[:space:]]|$)'

# skip_opts ARGOPTS: advance i past leading -options; an option listed in the
# space-separated ARGOPTS also consumes the next token. `--` ends the options.
skip_opts() {
  local ao=" $1 "
  while [ "$i" -lt "$nw" ]; do
    case "${W[$i]}" in
      --) i=$((i + 1)); return 0 ;;
      -?*)
        case "$ao" in
          *" ${W[$i]} "*) i=$((i + 2)) ;;
          *) i=$((i + 1)) ;;
        esac
        ;;
      *) return 0 ;;
    esac
  done
}

is_protected() { # is_protected REFSPEC
  local r=${1#+}
  r=${r##*:}
  r=${r#refs/heads/}
  case "$r" in main | master | trunk | develop | release | prod | production | release/* | releases/* | prod/*) return 0 ;; esac
  return 1
}

# shellcheck disable=SC2016,SC2088 # literal $ and ~ are matched as text
check_rm() {
  local i=$(($1 + 1)) rec=0 frc=0 dang=0 tok npath=0 only="" opts=1
  while [ "$i" -lt "$nw" ]; do
    tok=${W[$i]}
    if [ "$opts" -eq 1 ]; then
      case "$tok" in
        --) opts=0; i=$((i + 1)); continue ;;
        --recursive) rec=1; i=$((i + 1)); continue ;;
        --force) frc=1; i=$((i + 1)); continue ;;
        --*) i=$((i + 1)); continue ;;
        -?*)
          case "$tok" in *[rR]*) rec=1 ;; esac
          case "$tok" in *f*) frc=1 ;; esac
          i=$((i + 1))
          continue
          ;;
      esac
    fi
    npath=$((npath + 1))
    only=$tok
    case "$tok" in
      / | '/*' | '~' | '~/' | '~/*' | '$HOME' | '$HOME/' | '$HOME/*' | '${HOME}' | '${HOME}/' | '${HOME}/*' | . | .. | ./ | ../ | './*' | '../*') dang=1 ;;
    esac
    i=$((i + 1))
  done
  if [ "$rec" -eq 1 ] && [ "$frc" -eq 1 ] && [ "$dang" -eq 1 ]; then
    deny "recursive forced rm of a root, home, current, or parent directory"
  elif [ "$rec" -eq 1 ]; then
    if [ "$frc" -eq 1 ] && [ "$npath" -eq 1 ]; then
      # Routine cleanup of a regenerable build directory: relative, no `..`.
      only=${only#./}
      only=${only%/}
      case "$only" in
        *..* | /* | '~'* | *'$'* | *'*'*) ;;
        node_modules | dist | build | target | .venv | __pycache__ | .next | .cache | coverage | */node_modules | */dist | */build | */target | */.venv | */__pycache__ | */.next | */.cache | */coverage) return 0 ;;
      esac
    fi
    ask "recursive rm deletes a directory tree"
  fi
}

check_git() {
  local i=$(($1 + 1)) sub="" tok
  # Skip global options to find the subcommand.
  while [ "$i" -lt "$nw" ]; do
    tok=${W[$i]}
    case "$tok" in
      -C | -c | --git-dir | --work-tree | --namespace | --exec-path) i=$((i + 2)) ;;
      -*) i=$((i + 1)) ;;
      *)
        sub=$tok
        break
        ;;
    esac
  done
  [ -n "$sub" ] || return 0
  local -a a=()
  local j=$((i + 1))
  while [ "$j" -lt "$nw" ]; do
    a[${#a[@]}]=${W[$j]}
    j=$((j + 1))
  done
  [ "${#a[@]}" -gt 0 ] || return 0

  local force=0 prot=0 del=0 delprot=0 npos=0 dd=0 r
  for tok in "${a[@]}"; do
    [ "$tok" = "--no-verify" ] && ask "git --no-verify skips hooks"
  done
  case "$sub" in
    push)
      for tok in "${a[@]}"; do
        if [ "$dd" -eq 0 ]; then
          case "$tok" in
            --) dd=1; continue ;;
            --force | --force-with-lease* | --force-if-includes) force=1; continue ;;
            --delete) del=1; continue ;;
            --*) continue ;;
            -?*)
              if [[ $tok =~ ^-[A-Za-z]+$ ]]; then
                case "$tok" in *f*) force=1 ;; esac
                case "$tok" in *d*) del=1 ;; esac
              fi
              continue
              ;;
          esac
        fi
        # First positional is the remote (never a branch); the rest are refspecs.
        npos=$((npos + 1))
        [ "$npos" -ge 2 ] || continue
        case "$tok" in +?*) force=1 ;; esac
        if is_protected "$tok"; then
          prot=1
          r=${tok#+}
          case "$r" in :?*) delprot=1 ;; esac
        fi
        r=${tok#+}
        case "$r" in :?*) del=1 ;; esac
      done
      if [ "$delprot" -eq 1 ] || { [ "$del" -eq 1 ] && [ "$prot" -eq 1 ]; }; then
        deny "deleting a protected remote branch (main/master/trunk/develop/release/prod/production, release/*, prod/*)"
      elif [ "$force" -eq 1 ] && [ "$prot" -eq 1 ]; then
        deny "force push to a protected branch (main/master/trunk/develop/release/prod/production, release/*, prod/*)"
      elif [ "$force" -eq 1 ]; then
        ask "force push rewrites remote history"
      fi
      [ "$del" -eq 1 ] && ask "git push --delete removes a remote ref"
      ;;
    reset)
      for tok in "${a[@]}"; do [ "$tok" = "--hard" ] && ask "git reset --hard discards local changes"; done
      ;;
    clean)
      for tok in "${a[@]}"; do
        case "$tok" in
          --force) ask "git clean -f deletes untracked files" ;;
          --*) ;;
          -*f*) ask "git clean -f deletes untracked files" ;;
        esac
      done
      ;;
    checkout | restore)
      local dot=0 staged=0 wt=0
      for tok in "${a[@]}"; do
        case "$tok" in
          .) dot=1 ;;
          --staged | -S) staged=1 ;;
          --worktree | -W) wt=1 ;;
        esac
      done
      if [ "$dot" -eq 1 ]; then
        # `git restore --staged .` only unstages; it leaves the working tree alone.
        if [ "$sub" = "restore" ] && [ "$staged" -eq 1 ] && [ "$wt" -eq 0 ]; then :; else
          ask "git $sub . discards working tree changes"
        fi
      fi
      ;;
    branch)
      for tok in "${a[@]}"; do [ "$tok" = "-D" ] && ask "git branch -D force-deletes a branch"; done
      ;;
    commit)
      for tok in "${a[@]}"; do
        case "$tok" in
          --*) ;;
          -*n*) [[ $tok =~ ^-[A-Za-z]+$ ]] && ask "git commit -n skips hooks" ;;
        esac
      done
      ;;
  esac
}

check_dd() {
  local j=$(($1 + 1))
  while [ "$j" -lt "$nw" ]; do
    case "${W[$j]}" in
      of=/dev/null | of=/dev/stdout | of=/dev/stderr | of=/dev/tty) ;;
      of=/dev/*) deny "dd writing to a /dev/ device" ;;
    esac
    j=$((j + 1))
  done
}

# Any unquoted `> /dev/<disk>` style redirect in the current segment.
check_redirs() {
  local j=0 tok tgt
  while [ "$j" -lt "$nw" ]; do
    tok=${W[$j]}
    if [ "${Q[$j]}" -eq 0 ]; then
      case "$tok" in
        *'>'*)
          tgt=${tok##*>}
          [ -n "$tgt" ] || tgt=${W[$((j + 1))]:-}
          case "$tgt" in
            /dev/sd* | /dev/hd* | /dev/nvme* | /dev/disk* | /dev/rdisk*) deny "redirecting output to a raw disk device" ;;
          esac
          ;;
      esac
    fi
    j=$((j + 1))
  done
}

# scan_code STRING: re-scan a script given to `-c` or `eval`.
scan_code() {
  if [[ $1 =~ $re_dl_subst ]]; then
    deny "running a downloaded script via command substitution"
  fi
  scan "$1" $((depth + 1))
}

# resolve_cmd FROM DOSCAN: skip keywords, VAR=val prefixes and wrapper commands
# from index FROM. Sets rc_i (index of the real command, or nw if none),
# rc_sudo and rc_lookup (`command -v`). DOSCAN=1 also scans `env -S` strings.
resolve_cmd() {
  local i=$1 doscan=$2 tok b
  rc_sudo=0
  rc_lookup=0
  while [ "$i" -lt "$nw" ]; do
    tok=${W[$i]}
    if [ "${Q[$i]}" -eq 0 ]; then
      case "$tok" in
        if | then | elif | else | while | until | do | '{' | '}' | '!')
          i=$((i + 1))
          continue
          ;;
      esac
    fi
    if [[ $tok =~ $re_assign ]]; then
      i=$((i + 1))
      continue
    fi
    b=${tok##*/}
    case "$b" in
      sudo | doas)
        rc_sudo=1
        i=$((i + 1))
        skip_opts "-u -g -h -p -C -r -t -U -D -R -T --user --group --host --prompt --close-from --role --type --other-user --chdir --chroot --command-timeout"
        ;;
      env)
        i=$((i + 1))
        while [ "$i" -lt "$nw" ]; do
          case "${W[$i]}" in
            -S | --split-string)
              [ "$doscan" -eq 1 ] && [ "$((i + 1))" -lt "$nw" ] && scan_code "${W[$((i + 1))]}"
              i=$((i + 2))
              ;;
            --split-string=*)
              [ "$doscan" -eq 1 ] && scan_code "${W[$i]#*=}"
              i=$((i + 1))
              ;;
            -S?*)
              [ "$doscan" -eq 1 ] && scan_code "${W[$i]#-S}"
              i=$((i + 1))
              ;;
            -u | -C | --unset | --chdir) i=$((i + 2)) ;;
            --) i=$((i + 1)); break ;;
            -?*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        ;;
      command | builtin)
        i=$((i + 1))
        while [ "$i" -lt "$nw" ]; do
          case "${W[$i]}" in
            -v | -V) rc_lookup=1; rc_i=$nw; return 0 ;; # lookup only, runs nothing
            -?*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        ;;
      nohup | setsid | unbuffer | caffeinate | taskpolicy)
        i=$((i + 1))
        skip_opts "-t -w"
        ;;
      exec)
        i=$((i + 1))
        skip_opts "-a"
        ;;
      time)
        i=$((i + 1))
        skip_opts "-f -o --format --output"
        ;;
      nice)
        i=$((i + 1))
        skip_opts "-n --adjustment"
        ;;
      stdbuf)
        i=$((i + 1))
        skip_opts "-i -o -e --input --output --error"
        ;;
      ionice)
        i=$((i + 1))
        skip_opts "-c -n -p -P -u -t"
        ;;
      chrt)
        i=$((i + 1))
        skip_opts "-p"
        [ "$i" -lt "$nw" ] && i=$((i + 1)) # priority
        ;;
      timeout)
        i=$((i + 1))
        skip_opts "-s -k --signal --kill-after"
        [ "$i" -lt "$nw" ] && i=$((i + 1)) # duration
        ;;
      xargs)
        i=$((i + 1))
        skip_opts "-I -n -P -L -s -E -d -a -J -R -S --max-args --max-procs --max-lines --max-chars --delimiter --arg-file --replace --eof"
        ;;
      *) break ;;
    esac
  done
  rc_i=$i
}

# analyze FROM: find the command at or after index FROM and run its checks.
analyze() {
  local i tok b sudo k script
  resolve_cmd "$1" 1
  i=$rc_i
  sudo=$rc_sudo
  [ "$rc_lookup" -eq 0 ] || return 0

  [ "$sudo" -eq 1 ] && ask "sudo runs with elevated privileges"
  if [ "$sudo" -eq 1 ] && [ "$pipe_dl" -eq 1 ]; then
    deny "piping a download (curl/wget) into a shell or sudo"
  fi
  [ "$i" -lt "$nw" ] || return 0

  b=${W[$i]##*/}
  case "$b" in
    rm) check_rm "$i" ;;
    git) check_git "$i" ;;
    dd) check_dd "$i" ;;
    mkfs | mkfs.* | newfs | newfs_*) deny "mkfs/newfs (creates a filesystem, destroys data)" ;;
    diskutil)
      k=$((i + 1))
      while [ "$k" -lt "$nw" ]; do
        tok=$(printf '%s' "${W[$k]}" | tr '[:upper:]' '[:lower:]')
        case "$tok" in
          erase* | secureerase* | partitiondisk* | zerodisk | randomdisk) deny "diskutil $tok destroys disk contents" ;;
        esac
        k=$((k + 1))
      done
      ;;
    curl | wget)
      seg_dl=1
      [ "$pending_dl" -eq 1 ] && deny "running a downloaded script via process or command substitution"
      ;;
    sh | bash | zsh | dash | ksh | ash)
      seg_shell=1
      [ "$pipe_dl" -eq 1 ] && deny "piping a download (curl/wget) into a shell or sudo"
      [ "$pipe_any" -eq 1 ] && ask "piping data into a shell executes it"
      k=$((i + 1))
      while [ "$k" -lt "$nw" ]; do
        tok=${W[$k]}
        case "$tok" in
          -o | +o | -O | +O | --rcfile | --init-file)
            k=$((k + 2))
            continue
            ;;
          '<<<'*)
            ask "here-string fed to a shell executes it"
            if [ "$tok" = "<<<" ]; then
              [ "$((k + 1))" -lt "$nw" ] && scan_code "${W[$((k + 1))]}"
              k=$((k + 1))
            else
              scan_code "${tok#<<<}"
            fi
            ;;
          --*) ;;
          -?* | +?*)
            if [[ $tok =~ ^-[A-Za-z]*c[A-Za-z]*$ ]] && [ "$((k + 1))" -lt "$nw" ]; then
              scan_code "${W[$((k + 1))]}"
              break
            fi
            ;;
          *) break ;;
        esac
        k=$((k + 1))
      done
      ;;
    eval)
      seg_shell=1
      script=""
      k=$((i + 1))
      while [ "$k" -lt "$nw" ]; do
        script="$script ${W[$k]}"
        k=$((k + 1))
      done
      [ -n "$script" ] && scan_code "$script"
      ;;
    source | .) seg_shell=1 ;;
    find)
      k=$((i + 1))
      while [ "$k" -lt "$nw" ]; do
        case "${W[$k]}" in
          -exec | -execdir | -ok | -okdir)
            analyze "$((k + 1))"
            ;;
        esac
        k=$((k + 1))
      done
      ;;
    chmod)
      local rflag=0 mode=0 j=$((i + 1))
      while [ "$j" -lt "$nw" ]; do
        case "${W[$j]}" in
          -*R* | --recursive) rflag=1 ;;
          777 | 0777 | a+rwx) mode=1 ;;
        esac
        j=$((j + 1))
      done
      [ "$rflag" -eq 1 ] && [ "$mode" -eq 1 ] && deny "chmod -R 777 makes a tree world-writable"
      ;;
    gh) adj_after "$i" pr merge && ask "gh pr merge merges a pull request" ;;
    glab) adj_after "$i" mr merge && ask "glab mr merge merges a merge request" ;;
    kubectl) has_after "$i" delete && ask "kubectl delete removes cluster resources" ;;
    terraform) has_after "$i" destroy apply && ask "terraform destroy/apply changes real infrastructure" ;;
    docker) adj_after "$i" system prune && ask "docker system prune deletes images, containers, and networks" ;;
    npm) has_after "$i" publish && ask "npm publish releases a package publicly" ;;
  esac
  return 0
}

# has_after START WORD...: any token after START equals any WORD.
has_after() {
  local j=$(($1 + 1)) p
  shift
  while [ "$j" -lt "$nw" ]; do
    for p in "$@"; do
      [ "${W[$j]}" = "$p" ] && return 0
    done
    j=$((j + 1))
  done
  return 1
}

# adj_after START A B: tokens A then B appear adjacently after START.
adj_after() {
  local j=$(($1 + 1))
  while [ "$((j + 1))" -lt "$nw" ]; do
    [ "${W[$j]}" = "$2" ] && [ "${W[$((j + 1))]}" = "$3" ] && return 0
    j=$((j + 1))
  done
  return 1
}

# scan STRING DEPTH: tokenize STRING into simple commands and check each one.
scan() {
  local s=$1 depth=$2
  if [ "$depth" -gt 6 ]; then
    ask "deeply nested shell code (bash -c / eval) was not fully inspected"
    return 0
  fi
  local n=${#s} i=0 c nx cur="" inword=0 curq=0 nw=0 q mp=-1
  local -a W=() Q=()
  local pipe_dl=0 pipe_any=0 pending_dl=0 seg_dl=0 seg_shell=0
  local -a hd_delim=() hd_dash=() hd_shell=()
  local nhd=0

  flush_word() {
    if [ "$inword" -eq 1 ]; then
      W[$nw]=$cur
      Q[$nw]=$curq
      nw=$((nw + 1))
    fi
    cur=""
    inword=0
    curq=0
  }

  end_segment() { # end_segment OP
    local op=$1
    seg_dl=0
    seg_shell=0
    if [ "$nw" -gt 0 ]; then
      analyze 0
      check_redirs
    fi
    case "$op" in
      '|')
        pipe_dl=$((pipe_dl | seg_dl))
        pipe_any=1
        ;;
      '(' | '$(' | ')' | '`' | '<(' | '>(' | $'\n')
        if [ "$nw" -gt 0 ]; then
          pipe_dl=0
          pipe_any=0
        fi
        ;;
      *)
        pipe_dl=0
        pipe_any=0
        ;;
    esac
    case "$op" in
      '<(' | '$(') pending_dl=$seg_shell ;;
      *) pending_dl=0 ;;
    esac
    W=()
    Q=()
    nw=0
  }

  # Do the words so far form a shell command (through wrappers)? For heredocs.
  seg_is_shell() {
    [ "$nw" -gt 0 ] || return 1
    resolve_cmd 0 0
    [ "$rc_lookup" -eq 0 ] && [ "$rc_i" -lt "$nw" ] || return 1
    case "${W[$rc_i]##*/}" in sh | bash | zsh | dash | ksh | ash) return 0 ;; esac
    return 1
  }

  # match_paren POS: set mp to the index of the ) matching the ( at POS (or -1).
  match_paren() {
    local j=$1 d=0 ch
    mp=-1
    while [ "$j" -lt "$n" ]; do
      ch=${s:$j:1}
      case "$ch" in
        '(') d=$((d + 1)) ;;
        ')')
          d=$((d - 1))
          if [ "$d" -eq 0 ]; then
            mp=$j
            return 0
          fi
          ;;
      esac
      j=$((j + 1))
    done
    return 1
  }

  while [ "$i" -lt "$n" ]; do
    c=${s:$i:1}
    case "$c" in
      "\\")
        nx=${s:$((i + 1)):1}
        if [ -z "$nx" ]; then
          i=$((i + 1))
        elif [ "$nx" = $'\n' ]; then
          i=$((i + 2))
        else
          cur="$cur$nx"
          inword=1
          curq=1
          i=$((i + 2))
        fi
        ;;
      "'")
        local rest=${s:$((i + 1))} body
        inword=1
        curq=1
        case "$rest" in
          *"'"*)
            body=${rest%%\'*}
            cur="$cur$body"
            i=$((i + ${#body} + 2))
            ;;
          *)
            cur="$cur$rest"
            i=$n
            ;;
        esac
        ;;
      '"')
        inword=1
        curq=1
        i=$((i + 1))
        while [ "$i" -lt "$n" ]; do
          c=${s:$i:1}
          [ "$c" = '"' ] && break
          if [ "$c" = "\\" ]; then
            nx=${s:$((i + 1)):1}
            case "$nx" in
              '"' | "\\" | '$' | '`')
                cur="$cur$nx"
                i=$((i + 2))
                continue
                ;;
              $'\n')
                i=$((i + 2))
                continue
                ;;
            esac
          fi
          cur="$cur$c"
          i=$((i + 1))
        done
        i=$((i + 1))
        ;;
      ' ' | $'\t' | $'\r')
        flush_word
        i=$((i + 1))
        ;;
      $'\n')
        flush_word
        end_segment $'\n'
        i=$((i + 1))
        # Consume heredoc bodies queued on the line that just ended.
        q=0
        while [ "$q" -lt "$nhd" ]; do
          local body="" line cmp adv rest
          while [ "$i" -lt "$n" ]; do
            rest=${s:$i}
            line=${rest%%$'\n'*}
            if [ "$line" = "$rest" ]; then adv=${#line}; else adv=$((${#line} + 1)); fi
            i=$((i + adv))
            cmp=$line
            if [ "${hd_dash[$q]}" -eq 1 ]; then
              while [ "${cmp:0:1}" = $'\t' ]; do cmp=${cmp:1}; done
            fi
            [ "$cmp" = "${hd_delim[$q]}" ] && break
            body="$body$line"$'\n'
          done
          [ "${hd_shell[$q]}" -eq 1 ] && scan_code "$body"
          q=$((q + 1))
        done
        nhd=0
        hd_delim=()
        hd_dash=()
        hd_shell=()
        ;;
      ';')
        flush_word
        end_segment ';'
        i=$((i + 1))
        ;;
      '&')
        nx=${s:$((i + 1)):1}
        if [ "$inword" -eq 1 ] && { [ "${cur: -1}" = ">" ] || [ "${cur: -1}" = "<" ]; }; then
          cur="$cur&" # 2>&1, >&2
          i=$((i + 1))
        elif [ "$inword" -eq 0 ] && [ "$nx" = ">" ]; then
          cur="&" # &>file
          inword=1
          i=$((i + 1))
        else
          flush_word
          if [ "$nx" = "&" ]; then
            end_segment '&&'
            i=$((i + 2))
          else
            end_segment '&'
            i=$((i + 1))
          fi
        fi
        ;;
      '|')
        flush_word
        nx=${s:$((i + 1)):1}
        if [ "$nx" = "|" ]; then
          end_segment '||'
          i=$((i + 2))
        elif [ "$nx" = "&" ]; then
          end_segment '|'
          i=$((i + 2))
        else
          end_segment '|'
          i=$((i + 1))
        fi
        ;;
      '(')
        local aclose=-1 abody
        nx=${s:$((i + 1)):1}
        if [ "$nx" = "(" ] && { { [ "$inword" -eq 1 ] && [ "${cur: -1}" = '$' ]; } || { [ "$nw" -eq 0 ] && [ "$inword" -eq 0 ]; }; }; then
          # $(( ... )) / (( ... )) arithmetic: `<<` there is a shift, not a heredoc.
          # Only when the inner ( closes right before the outer ) and the body
          # holds no command substitution (so `((rm x); ls)` is still scanned).
          match_paren "$i"
          aclose=$mp
          match_paren "$((i + 1))"
          abody=${s:$i:$((aclose - i + 1))}
          if [ "$aclose" -gt 0 ] && [ "$mp" -eq "$((aclose - 1))" ]; then
            case "$abody" in
              *'$('* | *'`'*) aclose=-1 ;;
            esac
          else
            aclose=-1
          fi
        fi
        if [ "$aclose" -gt 0 ]; then
          cur="$cur${s:$i:$((aclose - i + 1))}"
          inword=1
          i=$aclose
        elif [ "$inword" -eq 1 ] && [ "${cur: -1}" = '$' ]; then
          cur=${cur%?}
          flush_word
          end_segment '$('
        elif [ "$inword" -eq 1 ] && { [ "$cur" = "<" ] || [ "$cur" = ">" ]; } && [ "$curq" -eq 0 ]; then
          cur=""
          inword=0
          end_segment '<('
        else
          flush_word
          end_segment '('
        fi
        i=$((i + 1))
        ;;
      ')')
        flush_word
        end_segment ')'
        i=$((i + 1))
        ;;
      '`')
        flush_word
        end_segment '`'
        i=$((i + 1))
        ;;
      '<')
        if [ "${s:$i:3}" = "<<<" ]; then
          cur="$cur<<<"
          inword=1
          i=$((i + 3))
        elif [ "${s:$i:2}" = "<<" ]; then
          # Heredoc: read the delimiter word, queue it, drop both from the tokens.
          local dash=0 delim="" dc
          i=$((i + 2))
          if [ "${s:$i:1}" = "-" ]; then
            dash=1
            i=$((i + 1))
          fi
          while [ "${s:$i:1}" = " " ] || [ "${s:$i:1}" = $'\t' ]; do i=$((i + 1)); done
          while [ "$i" -lt "$n" ]; do
            dc=${s:$i:1}
            case "$dc" in
              ' ' | $'\t' | $'\n' | ';' | '&' | '|' | '(' | ')' | '<' | '>') break ;;
              "'")
                i=$((i + 1))
                while [ "$i" -lt "$n" ] && [ "${s:$i:1}" != "'" ]; do
                  delim="$delim${s:$i:1}"
                  i=$((i + 1))
                done
                i=$((i + 1))
                ;;
              '"')
                i=$((i + 1))
                while [ "$i" -lt "$n" ] && [ "${s:$i:1}" != '"' ]; do
                  delim="$delim${s:$i:1}"
                  i=$((i + 1))
                done
                i=$((i + 1))
                ;;
              "\\") i=$((i + 1)) ;;
              *)
                delim="$delim$dc"
                i=$((i + 1))
                ;;
            esac
          done
          hd_delim[$nhd]=$delim
          hd_dash[$nhd]=$dash
          # The words before `<<` (still in W) decide whether the body is code.
          local hs=0
          if [ "$nw" -gt 0 ] || [ "$inword" -eq 1 ]; then
            flush_word
            if seg_is_shell; then
              hs=1
              ask "here-document fed to a shell executes it"
            fi
          fi
          hd_shell[$nhd]=$hs
          nhd=$((nhd + 1))
        else
          cur="$cur<"
          inword=1
          i=$((i + 1))
        fi
        ;;
      '#')
        if [ "$inword" -eq 0 ]; then
          while [ "$i" -lt "$n" ] && [ "${s:$i:1}" != $'\n' ]; do i=$((i + 1)); done
        else
          cur="$cur#"
          i=$((i + 1))
        fi
        ;;
      *)
        cur="$cur$c"
        inword=1
        i=$((i + 1))
        ;;
    esac
  done
  flush_word
  end_segment ""
}

scan "$cmd" 0

if [ -n "$ask_reason" ]; then
  jq -n --arg r "bash-guard: $ask_reason" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}'
fi
exit 0
