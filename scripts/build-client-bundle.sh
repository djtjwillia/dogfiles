#!/usr/bin/env bash
# Builds the client bundle from claude/ plus the claude/client/ overlay:
#   dist/claude-bundle.tar.gz        generic (never contains MCP rules)
#   dist/claude-bundle-local.tar.gz  generic + local/mcp-permissions.local.json
#                                    (only when that gitignored fragment exists)
# Generated output is never committed. macOS /bin/bash 3.2 compatible.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
src="$root/claude"
client="$src/client"
dist="$root/dist"
out="$dist/claude-bundle"
tarball="$dist/claude-bundle.tar.gz"
local_stage="$dist/.stage-local"
local_tarball="$dist/claude-bundle-local.tar.gz"
fragment="$root/local/mcp-permissions.local.json"
hooks="readonly-bash.sh secret-scan.sh bash-guard.sh audit-log.sh"
agents="implementer reviewer verifier"

command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }

scratch=$(mktemp -d "${TMPDIR:-/tmp}/bundle-build.XXXXXX")
trap 'rm -rf "$scratch" "$local_stage"' EXIT

# assemble DIR [FRAGMENT]: stage a complete bundle in DIR.
assemble() {
  local d="$1" frag="${2:-}" h a f
  rm -rf "$d"
  mkdir -p "$d/agents" "$d/hooks" "$d/commands"

  # CLAUDE.md = base + blank line + client addendum (installed as bundle-CLAUDE.md).
  { cat "$src/CLAUDE.md"; echo; cat "$client/CLAUDE.append.md"; } > "$d/CLAUDE.md"

  # agents/ (explicit allowlist only)
  for a in $agents; do
    [ -f "$src/agents/$a.md" ] || { echo "missing agent: claude/agents/$a.md" >&2; exit 1; }
    cp "$src/agents/$a.md" "$d/agents/"
  done

  # hooks/ (explicit allowlist only)
  for h in $hooks; do
    [ -f "$src/hooks/$h" ] || { echo "missing hook: claude/hooks/$h" >&2; exit 1; }
    cp "$src/hooks/$h" "$d/hooks/$h"
    chmod 755 "$d/hooks/$h"
  done

  # commands/
  for f in "$client"/commands/*; do cp "$f" "$d/commands/"; done

  # settings.json: base deny/ask rules + overlay (+ optional local fragment), unioned and deduplicated.
  local fragfile="$frag"
  if [ -z "$frag" ]; then fragfile="$scratch/empty.json"; echo '{}' > "$fragfile"; fi
  jq -n --slurpfile base "$src/settings.json" --slurpfile ov "$client/settings.overlay.json" \
    --slurpfile fr "$fragfile" '
    def union(a; b):
      ((a // []) + (b // []))
      | reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end);
    $base[0] as $b | $ov[0] as $o | $fr[0] as $f
    | { env: ($o.env // {}),
        permissions: (
          { deny: union($b.permissions.deny; $o.permissions.deny),
            ask:  union(union($b.permissions.ask; $o.permissions.ask); $f.permissions.ask) }
          + (if (($f.permissions.allow // []) | length) > 0
             then { allow: union($o.permissions.allow; $f.permissions.allow) } else {} end) ),
        hooks: ($o.hooks // {}) }
  ' > "$d/settings.json"
  jq -e . "$d/settings.json" >/dev/null

  cp "$client/install.sh" "$d/install.sh"
  chmod 755 "$d/install.sh"
  cp "$client/README.md" "$d/README.md"
  echo "$version" > "$d/VERSION"
}

# pack DIR TARBALL: tar without mac metadata or owner leakage.
pack() {
  local d="$1" t="$2" flags
  export COPYFILE_DISABLE=1
  flags=""
  if tar --version 2>/dev/null | grep -qi 'gnu tar'; then
    flags="--owner=0 --group=0 --numeric-owner"
  else
    flags="--uid 0 --gid 0 --uname root --gname root"
    if tar --help 2>&1 | grep -q -- '--no-mac-metadata'; then flags="$flags --no-mac-metadata"; fi
  fi
  # shellcheck disable=SC2086 # flags is a deliberate word list
  tar $flags -czf "$t" -C "$(dirname "$d")" "$(basename "$d")"
}

# Leak terms: fixed strings (case-insensitive), at least 4 characters.
leak_terms() {
  local f="$scratch/terms.txt" w
  : > "$f"
  add() { [ "${#1}" -ge 4 ] && printf '%s\n' "$1" >> "$f"; return 0; }
  add "$(id -un 2>/dev/null || true)"
  local gname gemail
  gname=$(git config user.name 2>/dev/null || true)
  gemail=$(git config user.email 2>/dev/null || true)
  add "$gname"
  for w in $gname; do add "$w"; done
  add "${gemail%%@*}"
  for w in $(printf '%s' "${gemail%%@*}" | tr '+._-' '    '); do add "$w"; done
  add "$HOME"
  add "$(hostname -s 2>/dev/null || true)"
  add "/Users/"
  add "/home/"
  if [ -f "$root/local/leak-terms.txt" ]; then
    while IFS= read -r w; do add "$w"; done < "$root/local/leak-terms.txt"
  fi
  if [ -n "${BUNDLE_LEAK_TERMS:-}" ]; then
    while IFS= read -r w; do add "$w"; done <<EOF_T
$(printf '%s' "$BUNDLE_LEAK_TERMS" | tr ',' '\n')
EOF_T
  fi
  echo "$f"
}

# scan_tarball TARBALL LABEL [generic]: scan the archive headers and the extracted content.
# Paths are matched relative to the extraction root so a scratch dir under $HOME cannot false-fail.
scan_tarball() {
  local t="$1" label="$2" generic="${3:-}" x terms hits bad=0
  x=$(mktemp -d "$scratch/extract.XXXXXX")
  tar -xzf "$t" -C "$x"
  terms=$(leak_terms)
  if hits=$(tar tvzf "$t" | grep -iF -f "$terms"); then
    echo "LEAKAGE CHECK FAILED ($label): identifier in tar headers:" >&2
    echo "$hits" >&2
    bad=1
  fi
  if (cd "$x" && find . -name '._*' | grep -q .); then
    echo "LEAKAGE CHECK FAILED ($label): AppleDouble entries in archive:" >&2
    (cd "$x" && find . -name '._*') >&2
    bad=1
  fi
  # -a: treat binary as text so nothing is skipped silently.
  if hits=$(cd "$x" && grep -rnaiF -f "$terms" .); then
    echo "LEAKAGE CHECK FAILED ($label): identifier terms:" >&2
    echo "$hits" >&2
    bad=1
  fi
  if hits=$(cd "$x" && grep -rnaiE 'obsidian|herdr|things[ _-]?(3|sync|mcp)' .); then
    echo "LEAKAGE CHECK FAILED ($label): tooling identifiers:" >&2
    echo "$hits" >&2
    bad=1
  fi
  if hits=$(cd "$x" && find . | grep -iF -f "$terms"); then
    echo "LEAKAGE CHECK FAILED ($label): identifier in a path:" >&2
    echo "$hits" >&2
    bad=1
  fi
  if [ -n "$generic" ]; then
    if hits=$(cd "$x" && grep -rnaE 'mcp__[A-Za-z0-9_.-]+__[A-Za-z0-9_.-]+' . | grep -v '^\./claude-bundle/commands/mcp-inventory\.md:'); then
      echo "LEAKAGE CHECK FAILED ($label): mcp__<server>__<tool> names outside commands/mcp-inventory.md:" >&2
      echo "$hits" >&2
      bad=1
    fi
  fi
  [ "$bad" -eq 0 ] || exit 1
}

# validate_fragment FILE: only permissions.allow/ask, each entry a plain MCP tool name.
validate_fragment() {
  local f="$1"
  jq -e . "$f" >/dev/null 2>&1 || { echo "invalid fragment: not valid JSON" >&2; exit 1; }
  jq -e '(keys - ["permissions"]) | length == 0' "$f" >/dev/null || { echo "invalid fragment: unexpected top-level key" >&2; exit 1; }
  jq -e '(.permissions | type) == "object" and ((.permissions | keys) - ["allow", "ask"] | length == 0)' "$f" >/dev/null \
    || { echo "invalid fragment: unexpected key under permissions (only allow and ask are permitted)" >&2; exit 1; }
  local k
  for k in allow ask; do
    jq -e --arg k "$k" '(.permissions[$k] // []) | (type == "array") and all(.[]; type == "string" and test("^mcp__[A-Za-z0-9._-]+__[A-Za-z0-9._-]+$"))' "$f" >/dev/null \
      || { echo "invalid fragment: an entry in permissions.$k is not a plain mcp__<server>__<tool> name" >&2; exit 1; }
  done
}

version=$( (cd "$root" && git describe --always --dirty 2>/dev/null) || date -u +%Y%m%d%H%M%S)
case "$version" in
  *-dirty)
    if [ "${BUNDLE_ALLOW_DIRTY:-0}" = 1 ]; then
      echo "[bundle] note: working tree is dirty; keeping -dirty in VERSION (BUNDLE_ALLOW_DIRTY=1)"
    else
      version=${version%-dirty}
      echo "[bundle] note: working tree is dirty; stripped -dirty from VERSION (set BUNDLE_ALLOW_DIRTY=1 to keep it)"
    fi
    ;;
esac

rm -rf "$tarball" "$local_tarball"
mkdir -p "$dist"

assemble "$out"
jq -e '.permissions | (has("allow") | not)' "$out/settings.json" >/dev/null \
  || { echo "generic bundle must not carry permissions.allow" >&2; rm -rf "$out"; exit 1; }
pack "$out" "$tarball"
if ! scan_tarball "$tarball" generic generic; then
  rm -rf "$out" "$tarball"
  exit 1
fi
echo "[bundle] built $out (version $version)"
echo "[bundle] archive $tarball"

if [ -f "$fragment" ]; then
  validate_fragment "$fragment"
  mkdir -p "$local_stage"
  assemble "$local_stage/claude-bundle" "$fragment"
  pack "$local_stage/claude-bundle" "$local_tarball"
  if ! scan_tarball "$local_tarball" local; then
    rm -f "$local_tarball"
    exit 1
  fi
  echo "[bundle] archive $local_tarball (CONFIDENTIAL: contains MCP tool names)"
else
  echo "[bundle] no local/mcp-permissions.local.json; built the generic archive only (see task mcp:gen)"
fi
