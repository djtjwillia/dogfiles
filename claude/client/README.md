# Claude Code client bundle

Installs a Claude Code configuration for AWS Bedrock into `~/.claude` on macOS. It is additive and reversible, and it writes only under `~/.claude`.

## What it installs

- `bundle-CLAUDE.md`: operating rules plus output discipline for client work. Your own `CLAUDE.md` is never overwritten. The installer appends one marked block to it (creating the file if absent):

  ```
  <!-- bundle:begin -->
  @bundle-CLAUDE.md
  <!-- bundle:end -->
  ```

  The import resolves relative to `~/.claude/CLAUDE.md`. Re-running does not add a second block, and uninstall removes the block (and the file, if the installer created it and nothing else was added).
- `agents/`: `implementer`, `reviewer`, `verifier` subagents.
- `hooks/`: `readonly-bash.sh`, `secret-scan.sh`, `bash-guard.sh`, `audit-log.sh`.
- `commands/`: `/mcp-inventory`.
- `settings.json`: merged into your existing file (mode 0600). Bedrock and privacy env vars, extra `permissions.deny` rules, hook wiring. It never sets `statusLine`, `model`, or `spinnerVerbs`.

Merge rules: `permissions.{allow,ask,deny}` and `hooks.<Event>` arrays are unioned and deduplicated (re-running adds nothing). Bundle hook entries from an earlier version are replaced, so old and new never both run. `env` keys from the bundle overwrite yours, except `AWS_REGION` (see below). Every other key is preserved.

Safety rules:

- Symlinks are refused. If `settings.json`, `CLAUDE.md`, `agents/`, `hooks/` or `commands/` (or any file the bundle would write) is a symlink, the installer stops with an error before changing anything.
- Any existing file with the same name as a bundle file, that the bundle did not install earlier, is backed up to `~/.claude/.bundle-backup-<UTC timestamp>/` before it is overwritten, on every run.
- The settings merge is computed and validated first; the manifest is written before files are installed, so a failed run leaves a state that `--uninstall` can clean up.

## Install

Requires `jq` (`brew install jq`).

```sh
tar xzf claude-bundle.tar.gz
cd claude-bundle
./install.sh --dry-run --region <aws-region>   # preview, changes nothing
./install.sh --region <aws-region>
```

Region handling: with `--region`, `AWS_REGION` is set to that value. Without it, an existing `AWS_REGION` in your `settings.json` is preserved, and the bundle default (`us-east-1`) is used only when the key is absent.

## Bedrock prerequisites

The bundle sets `CLAUDE_CODE_USE_BEDROCK=1` and the region only. AWS credentials are yours: set `AWS_PROFILE` and sign in (for example `aws sso login --profile <profile>`) before starting `claude`. Your profile needs Bedrock model access in the chosen region.

## MCP inventory

Run `/mcp-inventory` inside Claude Code. It lists the names of all MCP tools grouped by server, with no tool calls and no data. Send the paste-ready list to the maintainer so tools can be classified as read or write.

## Maintainer: MCP permission rules and the two artifacts

`scripts/build-client-bundle.sh` always builds `dist/claude-bundle.tar.gz`, the generic bundle. It contains no MCP tool names, and the build fails if any appear outside `commands/mcp-inventory.md`.

If `local/mcp-permissions.local.json` exists (gitignored), it also builds `dist/claude-bundle-local.tar.gz`: the same bundle with that fragment unioned into `permissions.allow` and `permissions.ask`. **The local tarball contains MCP tool names and must be handled as confidential.** Do not commit it, attach it to tickets, or share it beyond the engagement. Both artifacts are leak-scanned after extraction.

Workflow:

1. Save the `/mcp-inventory` paste-ready list to `local/mcp-inventory.txt` (one full tool name per line).
2. `task mcp:gen SERVERS=a,b,c` writes `local/mcp-permissions.local.json`. Only the listed servers get rules; read-style tools go to `allow`, write-style and sensitive tools to `ask`, and tools it cannot classify get no rule (they keep the default prompt) and are printed to stderr.
3. `task bundle` builds both artifacts.
4. When the tool set may have changed, run `/mcp-inventory` again on the target machine, save the list to a file, and compare it:

   ```sh
   bash scripts/gen-mcp-permissions.sh --inventory local/mcp-inventory.txt --servers a,b,c --check new-inventory.txt
   ```

   It prints `added:` and `removed:` names for the in-scope servers and exits 1 if they differ. Regenerate after updating the inventory.

Optional `local/leak-terms.txt` (one term per line, gitignored) adds extra strings the leak scan rejects. The scan also derives the current user name, git name and email, home directory and hostname automatically.

## Hooks and their limits

- `secret-scan.sh` (before Edit/Write/MultiEdit/NotebookEdit): blocks writes that contain likely secrets.
- `bash-guard.sh` (before Bash): blocks risky shell commands.
- `readonly-bash.sh`: restricts the `reviewer` agent to read-only commands.
- `audit-log.sh` (after every tool): appends a metadata-only audit record.

The two before-hooks run through a fail-closed wrapper: a missing script, or any exit code other than 0 (a crash, for example), blocks the call with exit code 2. Output such as a permission prompt request passes through unchanged.

These are guardrails, not a sandbox. Pattern matching can be bypassed by indirection (encoded payloads, scripts that run other commands). Do not rely on them as the only control.

## Audit log

`audit-log.sh` runs after a tool call completes and records metadata only (timestamp, tool name), never file contents or command output. Calls that were denied or blocked before running are not logged. The log file is created with mode 0600 under `~/.claude`.

## Uninstall

```sh
./install.sh --uninstall            # or add --dry-run first
```

Removes the files listed in `~/.claude/.bundle-manifest`, restores any files that were backed up at install, removes the `CLAUDE.md` block, and strips only the entries the bundle added to `settings.json` (permission rules, hook entries, and env keys that still hold the bundle's value; a previous env value is restored). Changes you made after install are kept. `settings.json` is deleted only if it ends up empty and did not exist before install. If the backup directory recorded in the manifest is missing, uninstall stops without deleting anything. Backup directories are kept.
