# dogfiles

this cowdog has dotfiles!

Development environment as code. A single `task init` provisions a macOS workstation — Homebrew packages, shell, git identities, terminal — **and** a fully codified [Claude Code](https://docs.anthropic.com/en/docs/claude-code) setup. Both are managed with the same rigor as production infrastructure: idempotent, rendered from a canonical source, reviewable in git, and dry-run-able before anything touches the machine.

The repo is the source of truth. Deployed destinations (`~/.claude`, `~/.dotfiles`, `~/.gitconfig`, …) are outputs — never hand-edited.

## Claude Code setup

The `claude/` directory is a version-controlled Claude Code configuration, synced to `~/.claude` by task targets. It treats an agentic coding workflow as infrastructure worth codifying and reviewing.

**What lives in `claude/`:**

- **`CLAUDE.md`** — the Sazed persona and operating rules. The core rule is **plan by default**: no file edits until the user promotes the session.
- **`agents/`** — three lean subagents: `implementer`, `reviewer` (read-only, with a hook-enforced Bash allowlist), and `verifier`. `task tools:claude` mirrors this directory, so agents removed from the repo are pruned from `~/.claude/agents/`. The retired Synod council, charter, and eval harness live in [`archive/synod/`](archive/synod/).
- **`hooks/`** — `readonly-bash.sh`, the Bash allowlist hook used by the `reviewer` agent.
- **`commands/`** — custom slash commands (`summary`).
- **`skills/`** — vendored, customized skills: `handoff`, `obsidian-summary`, `obsidian-transcript`, and the `execute-github-issue` workflow skill (claim an issue, plan, approval gate, implement, review, PR linked to the issue, CI to green). Also `obsidian-daily-note` and `things-sync` (morning/evening daily-note passes and the daily-note → Things 3 push; see [`docs/daily-note.md`](docs/daily-note.md)).
- **`skills-chat/`** — five claude.ai-chat / Claude Desktop skills: chat variants of `obsidian-summary` and `obsidian-transcript` (adapted for a sandbox with no filesystem/git/session-log access), plus three vendored user-authored custom skills exported from claude.ai (`humanizer`, `prompt-coach`, `definitive-docs`). Built into upload-ready zips with `task tools:claude-skills-chat-zip` and uploaded manually via Settings → Capabilities → Skills — see [`docs/chat-skills.md`](docs/chat-skills.md).
- **`herdr/config.toml`** — herdr config with `pane_history` disabled, so agent output (which can contain secrets) is never written to disk.
- **`scheduled/`** — scheduled task definitions.
- **`settings.json`** — Claude Code settings. **`statusline-command.sh`** — a custom statusline.

**How it syncs:**

- `task tools:claude` installs the config files, **mirrors** `agents/` (`rsync --delete` — pruning agents removed from the repo), and **additively** syncs `commands/`.
- `task tools:claude-skills` syncs repo-owned skills: additive at the top level, per-skill mirror within each owned skill directory.

The mirror-vs-additive split is deliberate. `~/.claude` is co-tenanted with skills and commands this repo does not own, so a blanket `--delete` would clobber them. `agents/` is fully owned (safe to mirror); commands and top-level skills are shared (additive only).

**Client bundle** — `claude/client/` is a small overlay (`CLAUDE.append.md`, `settings.overlay.json`, `commands/`, `install.sh`, `README.md`) for a client macOS machine using AWS Bedrock. `task bundle` generates `dist/claude-bundle/` and `dist/claude-bundle.tar.gz` from `claude/` plus the overlay, so nothing is duplicated. The bundle holds `CLAUDE.md` (base plus addendum), the three agents, four hooks (`readonly-bash`, `secret-scan`, `bash-guard`, `audit-log`), the `/mcp-inventory` command, a merged `settings.json`, and `install.sh` (`--dry-run`, `--uninstall`, `--region`; jq-merges settings without clobbering user keys). The build fails if a leakage check finds personal or employer identifiers. It is generated and gitignored (`dist/`), never committed. `task bundle:test` exercises install, merge, idempotency, dry-run, and uninstall in a throwaway `HOME`; `task hooks:test` runs `tests/hooks/*.test.sh`.

**Daily note** — `daily-note/` is an opt-in, work-Mac-only module (not part of `task init`): Obsidian daily-note template and helper, Granola/Wispr plugin config, pinned Things 3 MCP registration, and Cowork scheduled-task prompts. Run `task daily-note` (or `daily-note:vault` / `daily-note:wispr-plugin` / `daily-note:things-mcp`; all support `DRY_RUN=true`). See [`docs/daily-note.md`](docs/daily-note.md).

**External skills** — some Claude Code skills are installed straight from third-party repos via the [`vercel-labs/skills`](https://github.com/vercel-labs/skills) CLI (`task tools:claude-skills-external`) rather than vendored into `claude/skills/`. See [`docs/external-skills.md`](docs/external-skills.md) for the full list and the rationale for what is excluded.

**Chat skills** — `claude/skills-chat/` holds five claude.ai-chat / Claude Desktop skills: `obsidian-summary`, `obsidian-transcript`, `humanizer`, `prompt-coach`, and `definitive-docs`. See [`docs/chat-skills.md`](docs/chat-skills.md).

## Setup

1. Install [go-task](https://taskfile.dev/): `brew install go-task/tap/go-task`. (`init.sh` also installs it if missing.)
2. Set up SSH auth and commit-signing keys. If your signing key differs from your auth key, add it with `ssh-add`.
3. Run `./init.sh` (or `task init` directly). `init.sh` ensures go-task is present, then runs `task init`.
4. Optional: create `~/.zshrc.local` for machine-local shell config you don't want tracked in the repo (internal tools, per-machine credentials bootstrapping, etc.) — `dotfiles/.zshrc` sources it automatically if present.

`task init` runs, in order:

```
brew:bundle → brew:upgrade → dotfiles:sync → tools:zshrc → config:git
→ tools:iterm2 → tools:p10k → tools:tmux → tools:dev-script
→ tools:claude → tools:claude-skills → tools:herdr → tools:node
```

`bootstrap:prereqs` (oh-my-zsh, Homebrew, tpm, zsh plugins) runs automatically as a dependency of `brew:bundle`.

**Manual steps after `task init`:**

- iTerm2 → menu bar → `Make iTerm2 Default Term`.
- Node LTS + global npm packages are installed by `tools:node`; adjust versions with `nvm` if needed.
- Install Tailscale if you use it.

## Usage

Every target is idempotent — re-running `task init` is safe at any time.

- `task init` — full bootstrap.
- `task dry-run` — preview everything `task init` would do, without changing the machine (alias for `task init DRY_RUN=true`).
- `DRY_RUN=true task init` — same preview, invoked directly.
- `task help` — list all available tasks.
- `task dotfiles:sync` / `task dotfiles:pull` — push repo dotfiles to `~/.dotfiles`, or pull live edits back into the repo.
- `task brew:bundle` / `task brew:dump` / `task brew:upgrade` — install from, refresh, or upgrade the Brewfile.
- `task config:git` — install base gitconfig + per-identity includes + `allowed_signers`.
- `task tools:zshrc | tmux | p10k | iterm2 | dev-script | herdr | node` — install individual dotfiles/tools.
- `task tools:claude` / `task tools:claude-skills` / `task tools:claude-skills-external` — sync Claude config, agents mirror, and commands, repo-owned skills, and external skills respectively.
- `task daily-note` (and `daily-note:vault | wispr-plugin | things-mcp`) — opt-in Obsidian daily-note setup for the work Mac; not part of `task init`. See [`docs/daily-note.md`](docs/daily-note.md).
- `task tools:claude-skills-chat-zip` — zip the claude.ai-chat / Claude Desktop skill variants in `claude/skills-chat/` for manual upload (not part of `task init`).

### Maintaining assets

- **Dotfiles** — edit inside `dotfiles/`, then `task dotfiles:sync` to apply (or `task dotfiles:pull` to bring live edits back).
- **iTerm2** — export preferences to `iterm2/com.googlecode.iterm2.plist`, then `task tools:iterm2` to install.
- **External skills** — installed via `task tools:claude-skills-external`; the human-readable index and exclusion rationale live in [`docs/external-skills.md`](docs/external-skills.md).

Keeping these directories as the source of truth keeps Taskfile changes predictable and reviewable.

## Design principles

- **Idempotence** — every task checks current state before acting; re-running `task init` is safe, and sync tasks no-op when nothing changed.
- **Dry-run safety** — `task dry-run` / `DRY_RUN=true task init` prints `[ok]` / `[change]` diffs without mutating the machine.
- **Persona separation** — work and personal identities are committed as per-identity git includes (`gitconfig-liatrio`, `gitconfig-personal`) plus `allowed_signers`, installed by `config:git`. Git's `includeIf` selects the identity by directory.
- **Secrets stay out of git** — `.gitignore` blocks private keys (`id_*`, `*_ed25519`, `*_rsa`, `*.pem`, `*.key`) and `.env`; only public `.pub` signing keys are committed. herdr `pane_history` is off so agent output — which can include secrets — is never written to disk.
- **Source-of-truth discipline** — the repo is canonical. Deployed destinations (`~/.claude`, `~/.dotfiles`, …) are rendered by task targets and never hand-edited.
