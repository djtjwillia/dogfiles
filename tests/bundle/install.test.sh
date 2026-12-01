#!/usr/bin/env bash
# Builds the client bundle and exercises install.sh against throwaway HOMEs.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
bundle="$root/dist/claude-bundle"
pass=0
fail=0

ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }
check() { # check DESC CMD...
  local desc=$1
  shift
  if "$@" >/dev/null 2>&1; then ok; else bad "$desc"; fi
}
checkfail() { # checkfail DESC CMD... (expects non-zero)
  local desc=$1
  shift
  if "$@" >/dev/null 2>&1; then bad "$desc"; else ok; fi
}

tmps=""
# shellcheck disable=SC2086 # tmps is a space-separated list of mktemp paths
cleanup() { [ -n "$tmps" ] && rm -rf $tmps; }
trap cleanup EXIT
newdir() { local d; d=$(mktemp -d "${TMPDIR:-/tmp}/bundle-test.XXXXXX"); tmps="$tmps $d"; echo "$d"; }
newhome() { newdir; }
inst() { # inst HOME args...
  local h=$1
  shift
  HOME="$h" /bin/bash "$bundle/install.sh" "$@"
}
mode_of() { stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1"; }
snap_outside() { # checksum listing of everything in HOME except .claude
  (cd "$1" && find . -not -path './.claude' -not -path './.claude/*' | LC_ALL=C sort | while IFS= read -r p; do
    if [ -f "$p" ]; then cksum < "$p" | sed "s|^|$p |"; else echo "$p"; fi
  done) | grep -vE '^\./(seed|after1)\.(json|md)'
}

# Syntax under the macOS system bash (3.2) where available.
for f in "$root/claude/client/install.sh" "$root/scripts/build-client-bundle.sh" "$root/scripts/gen-mcp-permissions.sh"; do
  check "bash -n $f" /bin/bash -n "$f"
done

# Build (includes the leakage scan on the extracted tarball).
if /bin/bash "$root/scripts/build-client-bundle.sh" >/dev/null 2>&1; then ok; else
  bad "build (incl. leakage check) failed"
  /bin/bash "$root/scripts/build-client-bundle.sh" 2>&1 | tail -20
  echo "pass=$pass fail=$fail"
  exit 1
fi
check "tarball exists" test -f "$root/dist/claude-bundle.tar.gz"
check "bundle excludes herdr hook" test ! -e "$bundle/hooks/herdr-agent-state.sh"
check "tarball: no AppleDouble entries" bash -c "! tar tzf '$root/dist/claude-bundle.tar.gz' | grep -q '/\\._'"
check "tarball: root-owned entries" bash -c "tar tzvf '$root/dist/claude-bundle.tar.gz' | awk '{print \$3}' | sort -u | grep -qx root"
check "generic settings: no permissions.allow" jq -e '.permissions | has("allow") | not' "$bundle/settings.json"
check "agents are the allowlist" bash -c "[ \"\$(ls '$bundle/agents' | tr '\n' ' ')\" = 'implementer.md reviewer.md verifier.md ' ]"

# (a) fresh install
h1=$(newhome)
inst "$h1" --region eu-west-1 >/dev/null 2>&1 || bad "fresh install exit"
c="$h1/.claude"
for f in bundle-CLAUDE.md CLAUDE.md settings.json .bundle-manifest commands/mcp-inventory.md agents/reviewer.md; do
  check "fresh: $f exists" test -f "$c/$f"
done
for h in readonly-bash secret-scan bash-guard audit-log; do
  check "fresh: hook $h executable" test -x "$c/hooks/$h.sh"
done
check "fresh: settings valid json" jq -e . "$c/settings.json"
check "fresh: settings mode 600" test "$(mode_of "$c/settings.json")" = 600
check "fresh: region honored" jq -e '.env.AWS_REGION == "eu-west-1"' "$c/settings.json"
check "fresh: bedrock env" jq -e '.env.CLAUDE_CODE_USE_BEDROCK == "1"' "$c/settings.json"
check "fresh: PreToolUse secret-scan (incl NotebookEdit)" jq -e '[.hooks.PreToolUse[] | select(.matcher=="Edit|Write|MultiEdit|NotebookEdit") | .hooks[].command | contains("secret-scan.sh")] | any' "$c/settings.json"
check "fresh: PreToolUse bash-guard" jq -e '[.hooks.PreToolUse[] | select(.matcher=="Bash") | .hooks[].command | contains("bash-guard.sh")] | any' "$c/settings.json"
check "fresh: PostToolUse audit-log" jq -e '[.hooks.PostToolUse[] | select(.matcher=="*") | .hooks[].command | contains("audit-log.sh")] | any' "$c/settings.json"
check "fresh: no statusLine/model" jq -e 'has("statusLine") or has("model") | not' "$c/settings.json"
check "fresh: CLAUDE.md is the import block" bash -c "[ \"\$(cat '$c/CLAUDE.md')\" = '<!-- bundle:begin -->
@bundle-CLAUDE.md
<!-- bundle:end -->' ]"

# (b) merge into pre-seeded settings and CLAUDE.md
h2=$(newhome)
mkdir -p "$h2/.claude"
printf '# My own rules\n\nBe kind.\n' > "$h2/.claude/CLAUDE.md"
cat > "$h2/.claude/settings.json" <<'JSON'
{
  "theme": "dark",
  "model": "opus",
  "env": {"KEEP_ME": "yes", "AWS_REGION": "ap-south-1"},
  "permissions": {"allow": ["Bash(ls*)"], "deny": ["Read(**/.env*)"]},
  "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "echo user-hook"}]}]}
}
JSON
cp "$h2/.claude/settings.json" "$h2/seed.json"
cp "$h2/.claude/CLAUDE.md" "$h2/seed.md"
snap_before=$(snap_outside "$h2")
inst "$h2" --region eu-west-1 >/dev/null 2>&1 || bad "merge install exit"
s="$h2/.claude/settings.json"
check "merge: theme kept" jq -e '.theme == "dark"' "$s"
check "merge: model kept" jq -e '.model == "opus"' "$s"
check "merge: user env kept" jq -e '.env.KEEP_ME == "yes"' "$s"
check "merge: --region overwrites" jq -e '.env.AWS_REGION == "eu-west-1"' "$s"
check "merge: user allow kept" jq -e '.permissions.allow == ["Bash(ls*)"]' "$s"
check "merge: bundle deny added" jq -e '.permissions.deny | index("Read(~/.ssh/**)") != null and index("Read(**/*.tfvars)") != null' "$s"
check "merge: deny not duplicated" jq -e '[.permissions.deny[] | select(. == "Read(**/.env*)")] | length == 1' "$s"
check "merge: user hook kept" jq -e '[.hooks.PreToolUse[].hooks[].command | select(. == "echo user-hook")] | length == 1' "$s"
check "merge: bundle hooks added" jq -e '(.hooks.PreToolUse | length) == 3 and (.hooks.PostToolUse | length) == 1' "$s"
check "merge: backup has CLAUDE.md" bash -c "cat \"$h2\"/.claude/.bundle-backup-*/CLAUDE.md | cmp -s - \"$h2/seed.md\""
check "claude.md: user content preserved before block" bash -c "head -3 '$h2/.claude/CLAUDE.md' | cmp -s - '$h2/seed.md'"
check "claude.md: block present once" bash -c "[ \$(grep -c 'bundle:begin' '$h2/.claude/CLAUDE.md') = 1 ] && grep -qx '@bundle-CLAUDE.md' '$h2/.claude/CLAUDE.md'"
check "claude.md: bundle rules in bundle-CLAUDE.md" bash -c "cmp -s '$bundle/CLAUDE.md' '$h2/.claude/bundle-CLAUDE.md'"
check "outside .claude: nothing changed" test "$(snap_outside "$h2")" = "$snap_before"

# (c) idempotent re-run
cp "$s" "$h2/after1.json"
cp "$h2/.claude/CLAUDE.md" "$h2/after1.md"
inst "$h2" --region eu-west-1 >/dev/null 2>&1 || bad "re-run exit"
check "rerun: settings byte-identical" cmp -s "$s" "$h2/after1.json"
check "rerun: CLAUDE.md byte-identical" cmp -s "$h2/.claude/CLAUDE.md" "$h2/after1.md"
check "rerun: single backup dir" test "$(find "$h2/.claude" -maxdepth 1 -name '.bundle-backup-*' | wc -l | tr -d ' ')" = 1

# (d) dry-run changes nothing
h3=$(newhome)
inst "$h3" --dry-run >/dev/null 2>&1 || bad "dry-run exit"
check "dry-run: no .claude created" test ! -e "$h3/.claude"
inst "$h2" --dry-run >/dev/null 2>&1 || bad "dry-run (installed) exit"
check "dry-run: settings untouched" cmp -s "$s" "$h2/after1.json"
inst "$h2" --dry-run --uninstall >/dev/null 2>&1 || bad "dry-run uninstall exit"
check "dry-run uninstall: settings untouched" cmp -s "$s" "$h2/after1.json"

# (e) uninstall restores seeds
inst "$h2" --uninstall >/dev/null 2>&1 || bad "uninstall exit"
check "uninstall: settings restored (semantically)" bash -c "[ \"\$(jq -S . '$h2/.claude/settings.json')\" = \"\$(jq -S . '$h2/seed.json')\" ]"
check "uninstall: CLAUDE.md restored" cmp -s "$h2/.claude/CLAUDE.md" "$h2/seed.md"
check "uninstall: bundle-CLAUDE.md removed" test ! -e "$h2/.claude/bundle-CLAUDE.md"
check "uninstall: hooks removed" test ! -e "$h2/.claude/hooks/secret-scan.sh"
check "uninstall: agents removed" test ! -e "$h2/.claude/agents/reviewer.md"
check "uninstall: manifest removed" test ! -e "$h2/.claude/.bundle-manifest"
check "uninstall: nothing outside .claude changed" test "$(snap_outside "$h2")" = "$snap_before"
inst "$h1" --uninstall >/dev/null 2>&1 || bad "fresh uninstall exit"
check "uninstall fresh: settings removed" test ! -e "$h1/.claude/settings.json"
check "uninstall fresh: CLAUDE.md removed" test ! -e "$h1/.claude/CLAUDE.md"

# (g) region preservation
h4=$(newhome)
inst "$h4" >/dev/null 2>&1 || bad "region: fresh exit"
check "region: default applies when absent" jq -e '.env.AWS_REGION == "us-east-1"' "$h4/.claude/settings.json"
inst "$h4" --region eu-west-1 >/dev/null 2>&1 || bad "region: set exit"
inst "$h4" >/dev/null 2>&1 || bad "region: rerun exit"
check "region: omitted --region preserves existing" jq -e '.env.AWS_REGION == "eu-west-1"' "$h4/.claude/settings.json"
inst "$h4" --region us-west-2 >/dev/null 2>&1 || bad "region: change exit"
check "region: --region changes it" jq -e '.env.AWS_REGION == "us-west-2"' "$h4/.claude/settings.json"
h4b=$(newhome)
mkdir -p "$h4b/.claude"
echo '{"env":{"AWS_REGION":"ap-south-1"}}' > "$h4b/.claude/settings.json"
inst "$h4b" >/dev/null 2>&1 || bad "region: preseeded exit"
check "region: preseeded value preserved" jq -e '.env.AWS_REGION == "ap-south-1"' "$h4b/.claude/settings.json"
inst "$h4b" --uninstall >/dev/null 2>&1 || bad "region: preseeded uninstall exit"
check "region: preseeded value survives uninstall" jq -e '.env.AWS_REGION == "ap-south-1"' "$h4b/.claude/settings.json"

# (h) HOME with spaces
hs="$(newdir)/home with space"
mkdir -p "$hs"
snap_sp=$(snap_outside "$hs")
inst "$hs" --region eu-west-1 >/dev/null 2>&1 || bad "space: install exit"
check "space: installed" test -x "$hs/.claude/hooks/bash-guard.sh"
check "space: outside unchanged" test "$(snap_outside "$hs")" = "$snap_sp"
inst "$hs" --uninstall >/dev/null 2>&1 || bad "space: uninstall exit"
check "space: clean after uninstall" test ! -e "$hs/.claude/hooks/bash-guard.sh"

# (i) user edits after install survive uninstall
h5=$(newhome)
inst "$h5" --region eu-west-1 >/dev/null 2>&1 || bad "edits: install exit"
s5="$h5/.claude/settings.json"
jq '.theme = "light"
  | .env.USER_X = "1"
  | .env.AWS_REGION = "ap-south-1"
  | .permissions.allow = ((.permissions.allow // []) + ["Bash(git status)"])
  | .permissions.deny += ["Read(**/mine)"]
  | .hooks.PreToolUse += [{"matcher":"Bash","hooks":[{"type":"command","command":"echo mine"}]}]' "$s5" > "$h5/e.json" && cp "$h5/e.json" "$s5"
printf '\n# added later\n' >> "$h5/.claude/CLAUDE.md"
inst "$h5" --uninstall >/dev/null 2>&1 || bad "edits: uninstall exit"
check "edits: theme survives" jq -e '.theme == "light"' "$s5"
check "edits: user env survives" jq -e '.env.USER_X == "1" and .env.AWS_REGION == "ap-south-1"' "$s5"
check "edits: user allow survives" jq -e '.permissions.allow == ["Bash(git status)"]' "$s5"
check "edits: user deny survives, bundle deny gone" jq -e '.permissions.deny == ["Read(**/mine)"]' "$s5"
check "edits: only user hook remains" jq -e '[.hooks.PreToolUse[].hooks[].command] == ["echo mine"] and (.hooks | has("PostToolUse") | not)' "$s5"
check "edits: bundle env keys gone" jq -e '.env | has("CLAUDE_CODE_USE_BEDROCK") | not' "$s5"
check "edits: CLAUDE.md kept with user addition" grep -q 'added later' "$h5/.claude/CLAUDE.md"
check "edits: CLAUDE.md block gone" bash -c "! grep -q 'bundle:' '$h5/.claude/CLAUDE.md'"

# (j) pre-existing same-named hook is backed up and restored
h6=$(newhome)
mkdir -p "$h6/.claude/hooks"
printf '#!/bin/sh\necho mine\n' > "$h6/.claude/hooks/bash-guard.sh"
cp "$h6/.claude/hooks/bash-guard.sh" "$h6/mine.sh"
inst "$h6" >/dev/null 2>&1 || bad "backup: install exit"
check "backup: bundle hook installed over it" cmp -s "$h6/.claude/hooks/bash-guard.sh" "$bundle/hooks/bash-guard.sh"
check "backup: original saved" bash -c "cat '$h6'/.claude/.bundle-backup-*/hooks/bash-guard.sh | cmp -s - '$h6/mine.sh'"
inst "$h6" --uninstall >/dev/null 2>&1 || bad "backup: uninstall exit"
check "backup: original restored" cmp -s "$h6/.claude/hooks/bash-guard.sh" "$h6/mine.sh"

# (k) upgrade backs up a newly-shipped file the user already had, every run
h7=$(newhome)
inst "$h7" >/dev/null 2>&1 || bad "upgrade: install exit"
up=$(newdir)/claude-bundle
cp -R "$bundle" "$up"
printf 'bundle extra\n' > "$up/agents/extra.md"
printf 'user extra\n' > "$h7/.claude/agents/extra.md"
HOME="$h7" /bin/bash "$up/install.sh" >/dev/null 2>&1 || bad "upgrade: run exit"
check "upgrade: user file backed up" bash -c "cat '$h7'/.claude/.bundle-backup-*/agents/extra.md | grep -qx 'user extra'"
check "upgrade: new file installed" grep -qx 'bundle extra' "$h7/.claude/agents/extra.md"
HOME="$h7" /bin/bash "$up/install.sh" --uninstall >/dev/null 2>&1 || bad "upgrade: uninstall exit"
check "upgrade: user file restored on uninstall" grep -qx 'user extra' "$h7/.claude/agents/extra.md"

# (l) upgrade replaces stale bundle hook entries without duplicates
h8=$(newhome)
inst "$h8" >/dev/null 2>&1 || bad "stale: install exit"
s8="$h8/.claude/settings.json"
jq '(.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[0].command) = "\"$HOME/.claude/hooks/bash-guard.sh\" # old wrapper"
  | .hooks.PreToolUse += [{"matcher":"Bash","hooks":[{"type":"command","command":"echo user-hook"}]}]' "$s8" > "$h8/e.json" && cp "$h8/e.json" "$s8"
inst "$h8" >/dev/null 2>&1 || bad "stale: upgrade exit"
check "stale: one bash-guard entry" jq -e '[.hooks.PreToolUse[].hooks[].command | select(contains("bash-guard.sh"))] | length == 1' "$s8"
check "stale: old wrapper gone" jq -e '[.hooks.PreToolUse[].hooks[].command | select(contains("old wrapper"))] | length == 0' "$s8"
# shellcheck disable=SC2016 # jq program
check "stale: matches bundle wrapper" jq -e --slurpfile b "$bundle/settings.json" '[.hooks.PreToolUse[] | select(. == $b[0].hooks.PreToolUse[1])] | length == 1' "$s8"
check "stale: user hook kept" jq -e '[.hooks.PreToolUse[].hooks[].command | select(. == "echo user-hook")] | length == 1' "$s8"
check "stale: one secret-scan, one audit-log" jq -e '([.hooks.PreToolUse[].hooks[].command | select(contains("secret-scan.sh"))] | length == 1) and ([.hooks.PostToolUse[].hooks[].command | select(contains("audit-log.sh"))] | length == 1)' "$s8"

# (m) symlinks are refused
h9=$(newhome)
mkdir -p "$h9/.claude" "$h9/elsewhere"
echo '{"theme":"x"}' > "$h9/elsewhere/real.json"
ln -s "$h9/elsewhere/real.json" "$h9/.claude/settings.json"
checkfail "symlink: settings.json refused" inst "$h9"
check "symlink: target untouched" bash -c "[ \"\$(cat '$h9/elsewhere/real.json')\" = '{\"theme\":\"x\"}' ] && [ ! -e '$h9/.claude/.bundle-manifest' ]"
rm "$h9/.claude/settings.json"
echo mine > "$h9/elsewhere/c.md"
ln -s "$h9/elsewhere/c.md" "$h9/.claude/CLAUDE.md"
checkfail "symlink: CLAUDE.md refused" inst "$h9"
check "symlink: CLAUDE.md target untouched" bash -c "[ \"\$(cat '$h9/elsewhere/c.md')\" = mine ]"
rm "$h9/.claude/CLAUDE.md"
mkdir -p "$h9/elsewhere/hooks"
ln -s "$h9/elsewhere/hooks" "$h9/.claude/hooks"
checkfail "symlink: hooks dir refused" inst "$h9"
check "symlink: hooks target empty" bash -c "[ -z \"\$(ls -A '$h9/elsewhere/hooks')\" ]"

# (n) missing backup dir aborts uninstall without deleting
h10=$(newhome)
mkdir -p "$h10/.claude"
echo '{"theme":"x"}' > "$h10/.claude/settings.json"
inst "$h10" >/dev/null 2>&1 || bad "nobackup: install exit"
rm -rf "$h10"/.claude/.bundle-backup-*
checkfail "nobackup: uninstall aborts" inst "$h10" --uninstall
check "nobackup: files kept" bash -c "test -x '$h10/.claude/hooks/bash-guard.sh' && test -f '$h10/.claude/.bundle-manifest'"
check "nobackup: message names the cause" bash -c "HOME='$h10' /bin/bash '$bundle/install.sh' --uninstall 2>&1 | grep -q 'backup directory .* missing'"

# (o) fail-closed hook wrappers
w=$(newhome)
mkdir -p "$w/.claude/hooks"
wrap() { jq -r --arg m "$1" '.hooks.PreToolUse[] | select(.matcher == $m) | .hooks[0].command' "$bundle/settings.json"; }
run_wrap() { # run_wrap MATCHER NAME BODY -> sets wrc, wout
  printf '#!/bin/sh\n%s\n' "$3" > "$w/.claude/hooks/$2.sh"
  chmod 755 "$w/.claude/hooks/$2.sh"
  wout=$(printf 'STDIN-PAYLOAD' | HOME="$w" /bin/bash -c "$(wrap "$1")" 2>"$w/err")
  wrc=$?
}
sc_m='Edit|Write|MultiEdit|NotebookEdit'
run_wrap "$sc_m" secret-scan 'exit 1'
check "wrapper: crashing secret-scan (exit 1) -> 2" test "$wrc" -eq 2
check "wrapper: crash is explained" grep -q 'crashed (rc=1)' "$w/err"
run_wrap Bash bash-guard 'exit 1'
check "wrapper: crashing bash-guard (exit 1) -> 2" test "$wrc" -eq 2
run_wrap Bash bash-guard 'exit 139'
check "wrapper: signal-style exit -> 2" test "$wrc" -eq 2
run_wrap Bash bash-guard 'exit 2'
check "wrapper: deliberate exit 2 stays 2" test "$wrc" -eq 2
run_wrap Bash bash-guard 'exit 0'
check "wrapper: exit 0 passes" test "$wrc" -eq 0
run_wrap Bash bash-guard 'echo "{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}"; exit 0'
check "wrapper: ask JSON passes through with exit 0" bash -c "[ $wrc -eq 0 ] && [ '$wout' = '{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}' ]"
# shellcheck disable=SC2016 # script body is literal
run_wrap Bash bash-guard 'cat > "$HOME/stdin.out"; exit 0'
check "wrapper: stdin reaches the hook" bash -c "[ \"\$(cat '$w/stdin.out')\" = STDIN-PAYLOAD ]"
rm -f "$w/.claude/hooks/bash-guard.sh"
wout=$(printf x | HOME="$w" /bin/bash -c "$(wrap Bash)" 2>"$w/err"); wrc=$?
check "wrapper: missing hook -> 2" bash -c "[ $wrc -eq 2 ] && grep -q 'hook missing' '$w/err'"
check "wrapper: audit-log wrapper is non-blocking when missing" bash -c "HOME='$w' /bin/bash -c \"\$(jq -r '.hooks.PostToolUse[0].hooks[0].command' '$bundle/settings.json')\""

# (p) leakage scan is not tautological: plant seeded terms in a throwaway copy
lroot=$(newdir)
mkdir -p "$lroot/scripts"
cp -R "$root/claude" "$lroot/claude"
cp "$root/scripts/build-client-bundle.sh" "$lroot/scripts/"
export BUNDLE_LEAK_TERMS="zzfakeuser,zzfake term"
check "leak: clean copy builds" /bin/bash "$lroot/scripts/build-client-bundle.sh"
printf 'owned by zzfakeuser here\n' > "$lroot/claude/client/commands/plant.md"
checkfail "leak: seeded env term fails the build" /bin/bash "$lroot/scripts/build-client-bundle.sh"
check "leak: report names file:line" bash -c "/bin/bash '$lroot/scripts/build-client-bundle.sh' 2>&1 | grep -q 'plant.md:1:'"
unset BUNDLE_LEAK_TERMS
printf 'owned by zzfilterm here\n' > "$lroot/claude/client/commands/plant.md"
mkdir -p "$lroot/local"
echo zzfilterm > "$lroot/local/leak-terms.txt"
checkfail "leak: local/leak-terms.txt term fails the build" /bin/bash "$lroot/scripts/build-client-bundle.sh"
rm "$lroot/local/leak-terms.txt"
printf 'see mcp__acme-mcp__get_thing\n' > "$lroot/claude/client/commands/plant.md"
checkfail "leak: planted mcp__ name fails generic build" /bin/bash "$lroot/scripts/build-client-bundle.sh"
printf 'path /Users/someone/x\n' > "$lroot/claude/client/commands/plant.md"
checkfail "leak: /Users/ path fails" /bin/bash "$lroot/scripts/build-client-bundle.sh"
rm "$lroot/claude/client/commands/plant.md"

# (q) two artifacts when a local MCP fragment exists
echo '{"permissions":{"allow":["mcp__acme-mcp__get_thing"],"ask":["mcp__acme-mcp__create_thing"]}}' > "$lroot/local/mcp-permissions.local.json"
check "local: build with fragment" /bin/bash "$lroot/scripts/build-client-bundle.sh"
check "local: both tarballs exist" bash -c "test -f '$lroot/dist/claude-bundle.tar.gz' && test -f '$lroot/dist/claude-bundle-local.tar.gz'"
check "local: generic tarball has no MCP names" bash -c "! tar xzOf '$lroot/dist/claude-bundle.tar.gz' | grep -aq 'acme-mcp'"
lx=$(newdir)
tar xzf "$lroot/dist/claude-bundle-local.tar.gz" -C "$lx"
check "local: settings valid with unioned rules" jq -e '(.permissions.allow | index("mcp__acme-mcp__get_thing") != null) and (.permissions.ask | index("mcp__acme-mcp__create_thing") != null) and (.permissions.deny | length > 0) and ([.permissions.ask[]] | length == (unique | length))' "$lx/claude-bundle/settings.json"
check "local: generic dir still clean" bash -c "! grep -rqa 'acme-mcp' '$lroot/dist/claude-bundle'"
rm -f "$lroot/local/mcp-permissions.local.json"
check "local: absent fragment builds generic only" bash -c "/bin/bash '$lroot/scripts/build-client-bundle.sh' >/dev/null && test ! -e '$lroot/dist/claude-bundle-local.tar.gz'"

# (r) fragment validation, relative path scan, VERSION hygiene
echo '{"permissions":{"allow":["Bash(*)"],"ask":[]}}' > "$lroot/local/mcp-permissions.local.json"
checkfail "fragment: Bash(*) entry fails the build" /bin/bash "$lroot/scripts/build-client-bundle.sh"
check "fragment: failure names the list, not the value" bash -c "/bin/bash '$lroot/scripts/build-client-bundle.sh' 2>&1 | grep -q 'permissions.allow' && ! /bin/bash '$lroot/scripts/build-client-bundle.sh' 2>&1 | grep -q 'Bash('"
echo '{"permissions":{"allow":[],"deny":["Read(x)"]}}' > "$lroot/local/mcp-permissions.local.json"
checkfail "fragment: extra permissions key fails" /bin/bash "$lroot/scripts/build-client-bundle.sh"
echo '{"env":{"A":"1"},"permissions":{"allow":["mcp__acme-mcp__get_thing"]}}' > "$lroot/local/mcp-permissions.local.json"
checkfail "fragment: extra top-level key fails" /bin/bash "$lroot/scripts/build-client-bundle.sh"
rm -f "$lroot/local/mcp-permissions.local.json"
mkdir -p "$lroot/Users/scratch"
check "scan: scratch dir under /Users/ does not false-fail" env TMPDIR="$lroot/Users/scratch" /bin/bash "$lroot/scripts/build-client-bundle.sh"
check "version: -dirty stripped by default" bash -c "! grep -q dirty '$bundle/VERSION'"

# (f) leakage check on the built tree (generic identifiers)
check "leakage: no identifiers" bash -c "! grep -rniE '/Users/|obsidian|herdr|things[ _-]?(3|sync|mcp)' \"$bundle\""

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
