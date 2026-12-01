#!/usr/bin/env bash
# Installs the Claude Code client bundle into ~/.claude (additive, reversible).
# Compatible with macOS /bin/bash 3.2. Never prompts. Writes only under $HOME/.claude.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DEST="$HOME/.claude"
MANIFEST="$DEST/.bundle-manifest"
BEGIN_MARK='<!-- bundle:begin -->'
END_MARK='<!-- bundle:end -->'
DRY=0
UNINSTALL=0
REGION=""

usage() {
  cat <<'USAGE'
Usage: ./install.sh [--region REGION] [--dry-run] [--uninstall] [--help]

  --region REGION  AWS region written to env.AWS_REGION (default: keep your
                   existing value; the bundle default applies only if unset)
  --dry-run        Print every action; change nothing
  --uninstall      Remove only what this bundle added and restore backups
  --help           Show this help
USAGE
}

say() { echo "[bundle] $*"; }
die() { echo "[bundle] error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --uninstall) UNINSTALL=1 ;;
    --region)
      [ $# -ge 2 ] || die "--region needs a value"
      REGION="$2"
      shift
      ;;
    --help | -h) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done

if [ -n "$REGION" ]; then
  echo "$REGION" | grep -Eq '^[a-z]{2}(-[a-z]+)+-[0-9]+$' || die "invalid region: $REGION"
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "jq is required. Install it with: brew install jq" >&2
  exit 1
fi
if [ "$(uname)" != "Darwin" ]; then
  echo "[bundle] warning: this bundle targets macOS; continuing anyway" >&2
fi

# All temp files live in one directory that is always cleaned up.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/bundle-install.XXXXXX")
trap 'rm -rf "$WORK" "$DEST/.bundle-manifest.new" 2>/dev/null || true' EXIT

bundle_files() { # bundle-relative files (newline separated)
  (cd "$HERE" && {
    for d in agents hooks commands; do
      [ -d "$d" ] && find "$d" -type f ! -name '.DS_Store' ! -name '.gitkeep'
    done
    true
  }) | LC_ALL=C sort
}

safe_rel() { # reject absolute or traversing manifest paths
  case "$1" in
    /* | *..*) return 1 ;;
  esac
  return 0
}

manifest_get() { # manifest_get KEY -> first value
  [ -f "$MANIFEST" ] || return 0
  sed -n "s/^$1=//p" "$MANIFEST" | head -1
}

refuse_symlinks() { # refuse_symlinks REL...
  local rel
  for rel in "$@"; do
    [ -L "$DEST/$rel" ] && die "$DEST/$rel is a symlink; refusing to touch it (replace it with a regular file or directory first)"
  done
  return 0
}

block_text() { printf '%s\n@bundle-CLAUDE.md\n%s\n' "$BEGIN_MARK" "$END_MARK"; }

block_counts() { # block_counts FILE -> "BEGINS ENDS"
  local b e
  b=$(grep -cxF "$BEGIN_MARK" "$1" || true)
  e=$(grep -cxF "$END_MARK" "$1" || true)
  echo "$b $e"
}

# Remove the marked block (and the blank line the installer put before it).
strip_block() { # strip_block FILE > stdout
  awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
    $0 == b { skip = 1; held = 0; next }
    skip && $0 == e { skip = 0; next }
    skip { next }
    { if (held) { print ""; held = 0 }
      if ($0 == "") { held = 1; next }
      print }
    END { if (held) print "" }' "$1"
}

[ -L "$DEST" ] && die "$DEST is a symlink; refusing to use it"
refuse_symlinks settings.json CLAUDE.md bundle-CLAUDE.md agents hooks commands

# ---------------------------------------------------------------- uninstall
if [ "$UNINSTALL" -eq 1 ]; then
  [ -f "$MANIFEST" ] || die "no manifest at $MANIFEST; nothing to uninstall"
  backup=$(manifest_get backup)
  if [ -n "$backup" ] && [ "$backup" != "none" ] && [ ! -d "$backup" ]; then
    die "the backup directory recorded in the manifest is missing ($backup); aborting without changes. Restore it or remove $MANIFEST manually."
  fi
  [ -n "$backup" ] || backup="none"
  say "uninstalling (version $(manifest_get version))"
  files=$(sed -n 's/^file=//p' "$MANIFEST")
  settings_existed=$(manifest_get settings_existed)
  claude_created=$(manifest_get claude_md_created)
  added=$(manifest_get added); [ -n "$added" ] || added='{}'
  envset=$(manifest_get envset); [ -n "$envset" ] || envset='{}'
  envprev=$(manifest_get envprev); [ -n "$envprev" ] || envprev='{}'
  for j in "$added" "$envset" "$envprev"; do
    printf '%s' "$j" | jq -e 'type == "object"' >/dev/null 2>&1 || die "manifest is corrupt; aborting without changes"
  done

  # Compute every result first; change nothing until all of it is valid.
  new_settings="$WORK/settings.out"
  has_settings=0
  if [ -f "$DEST/settings.json" ]; then
    has_settings=1
    # shellcheck disable=SC2016 # jq program, $ is jq syntax
    jq --argjson a "$added" --argjson s "$envset" --argjson p "$envprev" '
      def has_(arr; x): any((arr // [])[]; . == x);
      def stale: (.hooks // []) | any(.[]; (.command // "") | test("/\\.claude/hooks/(secret-scan|bash-guard|audit-log)\\.sh"));
      . as $e
      | (if (.permissions | type) == "object" then
           .permissions |= (reduce ("allow", "ask", "deny") as $k (.;
               if (.[$k] | type) == "array"
               then .[$k] |= map(select(. as $x | has_($a.permissions[$k]; $x) | not))
               else . end)
             | with_entries(select(.value != [])))
         else . end)
      | (if (.permissions | type) == "object" and .permissions == {} then del(.permissions) else . end)
      | (if (.hooks | type) == "object" then
           .hooks |= (with_entries(
               .key as $k
               | .value |= (if type == "array"
                            then map(select((. as $x | has_($a.hooks[$k]; $x)) or stale | not))
                            else . end))
             | with_entries(select(.value != [])))
         else . end)
      | (if (.hooks | type) == "object" and .hooks == {} then del(.hooks) else . end)
      | (if (.env | type) == "object" then
           .env |= (reduce ($s | keys[]) as $k (.;
               if has($k) and .[$k] == $s[$k]
               then (if ($p | has($k)) then .[$k] = $p[$k] else del(.[$k]) end)
               else . end))
         else . end)
      | (if (.env | type) == "object" and .env == {} then del(.env) else . end)
    ' "$DEST/settings.json" > "$new_settings" || die "could not compute settings.json cleanup; aborting without changes"
    jq -e 'type == "object"' "$new_settings" >/dev/null || die "settings cleanup produced invalid JSON; aborting without changes"
  fi

  new_claude="$WORK/claude.out"
  has_claude=0
  claude_remove=0
  if [ -f "$DEST/CLAUDE.md" ]; then
    has_claude=1
    read -r nb ne <<EOF_C
$(block_counts "$DEST/CLAUDE.md")
EOF_C
    if [ "$nb" -eq 1 ] && [ "$ne" -eq 1 ]; then
      strip_block "$DEST/CLAUDE.md" > "$new_claude"
      if [ "$claude_created" = "yes" ] && [ -z "$(tr -d '[:space:]' < "$new_claude")" ]; then claude_remove=1; fi
    elif [ "$nb" -eq 0 ] && [ "$ne" -eq 0 ]; then
      cp "$DEST/CLAUDE.md" "$new_claude"
    else
      say "warning: unbalanced bundle markers in CLAUDE.md; leaving it unchanged"
      cp "$DEST/CLAUDE.md" "$new_claude"
    fi
  fi

  restore() { # restore REL (from backup when present)
    local rel="$1"
    if [ "$backup" != "none" ] && [ -f "$backup/$rel" ]; then
      if [ "$DRY" -eq 1 ]; then
        say "[dry-run] would restore $rel from $backup"
      else
        mkdir -p "$(dirname "$DEST/$rel")"
        cp -p "$backup/$rel" "$DEST/$rel"
        say "restored $rel"
      fi
    fi
  }

  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    safe_rel "$rel" || { say "skip unsafe manifest path: $rel"; continue; }
    if [ "$DRY" -eq 1 ]; then
      say "[dry-run] would remove $DEST/$rel"
    else
      rm -f "$DEST/$rel"
    fi
    restore "$rel"
  done <<EOF_FILES
$files
EOF_FILES

  if [ "$has_claude" -eq 1 ]; then
    if [ "$DRY" -eq 1 ]; then
      say "[dry-run] would remove the bundle block from CLAUDE.md"
    elif [ "$claude_remove" -eq 1 ]; then
      rm -f "$DEST/CLAUDE.md"
      say "removed CLAUDE.md (created by the bundle)"
    else
      cp "$new_claude" "$DEST/CLAUDE.md"
      say "removed the bundle block from CLAUDE.md"
    fi
  fi
  if [ "$has_settings" -eq 1 ]; then
    if [ "$DRY" -eq 1 ]; then
      say "[dry-run] would remove only bundle-added entries from settings.json"
    elif [ "$settings_existed" = "no" ] && jq -e '. == {}' "$new_settings" >/dev/null; then
      rm -f "$DEST/settings.json"
      say "removed settings.json (created by the bundle)"
    else
      cp "$new_settings" "$DEST/settings.json"
      say "removed bundle entries from settings.json"
    fi
  fi
  if [ "$DRY" -eq 1 ]; then
    say "[dry-run] would remove $MANIFEST"
  else
    rm -f "$MANIFEST"
    for d in agents hooks commands; do rmdir "$DEST/$d" 2>/dev/null || true; done
    say "done. Backups are kept in ${backup}"
  fi
  exit 0
fi

# ------------------------------------------------------------------ install
[ -f "$HERE/CLAUDE.md" ] && [ -f "$HERE/settings.json" ] || die "run from an extracted bundle (CLAUDE.md/settings.json missing)"
jq -e . "$HERE/settings.json" >/dev/null || die "bundle settings.json is invalid"
version=$(cat "$HERE/VERSION" 2>/dev/null || echo unknown)
if [ -f "$DEST/settings.json" ]; then
  jq -e 'type == "object"' "$DEST/settings.json" >/dev/null 2>&1 \
    || die "existing $DEST/settings.json is not a valid JSON object; fix it first"
fi
[ "$DRY" -eq 1 ] && say "DRY RUN: no changes will be made"
say "installing bundle version $version into $DEST"

files=$(bundle_files)
all_files="bundle-CLAUDE.md
$files"
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  refuse_symlinks "$rel"
done <<EOF_S
$all_files
EOF_S

old_files=""
old_backup=""
first=1
if [ -f "$MANIFEST" ]; then
  first=0
  old_files=$(sed -n 's/^file=//p' "$MANIFEST")
  old_backup=$(manifest_get backup)
fi
old_added=$(manifest_get added); [ -n "$old_added" ] || old_added='{}'
old_envset=$(manifest_get envset); [ -n "$old_envset" ] || old_envset='{}'
old_envprev=$(manifest_get envprev); [ -n "$old_envprev" ] || old_envprev='{}'
if [ "$first" -eq 1 ]; then
  if [ -f "$DEST/settings.json" ]; then settings_existed=yes; else settings_existed=no; fi
  claude_created=no
  [ -f "$DEST/CLAUDE.md" ] || claude_created=yes
else
  settings_existed=$(manifest_get settings_existed)
  claude_created=$(manifest_get claude_md_created)
fi

# 1. Compute and validate the settings merge before touching anything.
# Arrays are unioned and deduplicated; stale bundle hook entries are replaced;
# env keys from the bundle overwrite, except AWS_REGION which keeps an existing
# value unless --region is given. Every other existing key is preserved.
if [ -f "$DEST/settings.json" ]; then base="$DEST/settings.json"; else base="$WORK/empty.json"; echo '{}' > "$base"; fi
bundle_settings="$WORK/bundle.json"
if [ -n "$REGION" ]; then
  jq --arg r "$REGION" '.env.AWS_REGION = $r' "$HERE/settings.json" > "$bundle_settings"
elif jq -e '.env.AWS_REGION != null' "$base" >/dev/null 2>&1; then
  jq 'del(.env.AWS_REGION)' "$HERE/settings.json" > "$bundle_settings"
else
  cp "$HERE/settings.json" "$bundle_settings"
fi
# shellcheck disable=SC2016 # jq program, $ is jq syntax
jq -n --slurpfile e "$base" --slurpfile b "$bundle_settings" \
  --argjson oa "$old_added" --argjson os "$old_envset" --argjson op "$old_envprev" '
  def union(a; b):
    ((a // []) + (b // []))
    | reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end);
  def has_(arr; x): any((arr // [])[]; . == x);
  def minus(a; b): (a // []) | map(select(. as $x | has_(b; $x) | not));
  def stale: (.hooks // []) | any(.[]; (.command // "") | test("/\\.claude/hooks/(secret-scan|bash-guard|audit-log)\\.sh"));
  $e[0] as $e | $b[0] as $b
  | ($e
     | if (.hooks | type) == "object" then
         .hooks |= with_entries(
           .key as $k
           | .value |= (if type == "array"
                        then map(select((. as $x | has_($b.hooks[$k]; $x)) or (stale | not)))
                        else . end))
       else . end) as $e0
  | ($e0
     | .env = ((.env // {}) + ($b.env // {}))
     | .permissions = (
         (.permissions // {})
         + ( reduce ("allow", "ask", "deny") as $k ({};
               if (($e0.permissions[$k] // null) != null) or (($b.permissions[$k] // null) != null)
               then .[$k] = union($e0.permissions[$k]; $b.permissions[$k]) else . end) ) )
     | .hooks = (
         (.hooks // {})
         + ( reduce ((($e0.hooks // {}) + ($b.hooks // {})) | keys[]) as $k ({};
               .[$k] = union($e0.hooks[$k]; $b.hooks[$k])) ) )) as $merged
  | { merged: $merged,
      added: {
        permissions: (reduce ("allow", "ask", "deny") as $k ({};
          (union($oa.permissions[$k]; minus($b.permissions[$k]; $e0.permissions[$k]))) as $v
          | if ($v | length) > 0 then .[$k] = $v else . end)),
        hooks: (reduce ((($oa.hooks // {}) + ($b.hooks // {})) | keys[]) as $k ({};
          (union($oa.hooks[$k]; minus($b.hooks[$k]; $e0.hooks[$k]))) as $v
          | if ($v | length) > 0 then .[$k] = $v else . end)) },
      envset: (($os // {}) + (($b.env // {}) | with_entries(.value = $merged.env[.key]))),
      envprev: (($op // {})
        + ((($b.env // {}) | keys)
           | map(select(. as $k | (($os // {}) | has($k) | not) and (($e.env // {}) | has($k))))
           | map({key: ., value: $e.env[.]}) | from_entries)) }
' > "$WORK/plan.json" || die "could not compute the settings merge; aborting before any change"
jq -e '.merged | type == "object"' "$WORK/plan.json" >/dev/null || die "merged settings.json is invalid; aborting before any change"
jq '.merged' "$WORK/plan.json" > "$WORK/settings.new"
new_added=$(jq -c '.added' "$WORK/plan.json")
new_envset=$(jq -c '.envset' "$WORK/plan.json")
new_envprev=$(jq -c '.envprev' "$WORK/plan.json")
region_now=$(jq -r '.env.AWS_REGION // "unset"' "$WORK/settings.new")

# 2. Compute the CLAUDE.md import block.
claude_new="$WORK/claude.new"
if [ -f "$DEST/CLAUDE.md" ]; then
  read -r nb ne <<EOF_C
$(block_counts "$DEST/CLAUDE.md")
EOF_C
  if [ "$nb" -eq 0 ] && [ "$ne" -eq 0 ]; then
    {
      cat "$DEST/CLAUDE.md"
      if [ -s "$DEST/CLAUDE.md" ]; then
        [ -z "$(tail -c1 "$DEST/CLAUDE.md")" ] || echo
        echo
      fi
      block_text
    } > "$claude_new"
  elif [ "$nb" -eq 1 ] && [ "$ne" -eq 1 ]; then
    cp "$DEST/CLAUDE.md" "$claude_new"
  else
    die "unbalanced bundle markers in $DEST/CLAUDE.md; fix or remove them first"
  fi
else
  block_text > "$claude_new"
fi

# 3. Back up pre-existing differing files that are not bundle-owned (every run).
ts=$(date -u +%Y%m%dT%H%M%SZ)
backup_dir=""
if [ -n "$old_backup" ] && [ "$old_backup" != "none" ]; then
  if [ -d "$old_backup" ]; then
    backup_dir="$old_backup"
  else
    say "warning: recorded backup directory is missing ($old_backup); starting a new one"
  fi
fi
backup_file() { # backup_file REL
  local rel="$1"
  [ -f "$DEST/$rel" ] || return 0
  if [ "$DRY" -eq 1 ]; then
    say "[dry-run] would back up $rel"
    return 0
  fi
  if [ -z "$backup_dir" ]; then
    backup_dir="$DEST/.bundle-backup-$ts"
  fi
  [ -e "$backup_dir/$rel" ] && return 0
  mkdir -p "$backup_dir/$(dirname "$rel")"
  cp -p "$DEST/$rel" "$backup_dir/$rel"
}
if [ "$first" -eq 1 ]; then
  backup_file CLAUDE.md
  backup_file settings.json
fi
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  [ -f "$DEST/$rel" ] || continue
  if printf '%s\n' "$old_files" | grep -qxF -- "$rel"; then continue; fi
  src_rel="$rel"
  [ "$rel" = "bundle-CLAUDE.md" ] && src_rel="CLAUDE.md"
  cmp -s "$HERE/$src_rel" "$DEST/$rel" && continue
  backup_file "$rel"
done <<EOF_B
$all_files
EOF_B
manifest_backup="none"
[ -z "$backup_dir" ] || manifest_backup="$backup_dir"
[ "$DRY" -eq 1 ] || [ "$manifest_backup" = "none" ] || say "backups are in $manifest_backup"

if [ "$DRY" -eq 1 ]; then
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    say "[dry-run] would install $rel"
  done <<EOF_D
$all_files
EOF_D
  if [ -f "$DEST/CLAUDE.md" ] && cmp -s "$claude_new" "$DEST/CLAUDE.md"; then
    say "[dry-run] CLAUDE.md already has the bundle block"
  else
    say "[dry-run] would add the bundle block to CLAUDE.md"
  fi
  if [ -f "$DEST/settings.json" ] && cmp -s "$WORK/settings.new" "$DEST/settings.json"; then
    say "[dry-run] settings.json already up to date (AWS_REGION=$region_now)"
  else
    say "[dry-run] would merge settings.json (AWS_REGION=$region_now)"
  fi
  say "[dry-run] would write $MANIFEST"
  exit 0
fi

# 4. Manifest first (atomic), so a failure below leaves a consistent, removable state.
mkdir -p "$DEST"
{
  echo "version=$version"
  echo "backup=$manifest_backup"
  echo "settings_existed=$settings_existed"
  echo "claude_md_created=$claude_created"
  echo "added=$new_added"
  echo "envset=$new_envset"
  echo "envprev=$new_envprev"
  while IFS= read -r rel; do
    [ -n "$rel" ] && echo "file=$rel"
  done <<EOF_M
$all_files
EOF_M
} > "$DEST/.bundle-manifest.new"
mv "$DEST/.bundle-manifest.new" "$MANIFEST"

# 5. Install files.
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  src_rel="$rel"
  [ "$rel" = "bundle-CLAUDE.md" ] && src_rel="CLAUDE.md"
  case "$rel" in hooks/*) mode=755 ;; *) mode=644 ;; esac
  mkdir -p "$(dirname "$DEST/$rel")"
  cp "$HERE/$src_rel" "$DEST/$rel"
  chmod "$mode" "$DEST/$rel"
done <<EOF_F
$all_files
EOF_F

# 6. CLAUDE.md import block and settings.json.
if [ ! -f "$DEST/CLAUDE.md" ] || ! cmp -s "$claude_new" "$DEST/CLAUDE.md"; then
  cp "$claude_new" "$DEST/CLAUDE.md"
  say "added the bundle block to CLAUDE.md"
fi
cp "$WORK/settings.new" "$DEST/settings.json"
chmod 600 "$DEST/settings.json"
say "merged settings.json (AWS_REGION=$region_now)"
say "installed. Set AWS_PROFILE and sign in (aws sso login) before running claude."
