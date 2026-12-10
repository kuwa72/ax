# axs — cross-agent session picker

[![CI](https://github.com/kuwa72/ax/actions/workflows/ci.yml/badge.svg)](https://github.com/kuwa72/ax/actions)

[日本語版 / Japanese version](README.ja.md)

`axs` lists, previews, and resumes past sessions for `claude` / `codex` / `agy` (antigravity-cli) / `opencode` / `devin` / `aider` / `goose` / `omp` (oh-my-pi) / `vibe` (mistral-vibe) / `hermes` (hermes-agent) / `crush` / `pi` / `gemini` / `cmdc` (command-code) / `qwen` (qwen-code) / `droid` (factory droid) / `grok` (xAI grok-cli) / `kimi` (kimi-code) / `copilot` (github copilot cli) / `cline` / `tau` / `continue` / `kilo` / `mimo` (Xiaomi) / `codewhale` / `gptme` / `jcode` / `dsh` (DeepSeek Harness) from a single fzf/JSON interface.

![axs cross-agent session picker demo](images/demo.gif)

Existing tools (ccresume, ccsession, agf, cass, CCHV) do not cover all twenty-eight, especially `devin`, so this was built from scratch. Uses only the Python standard library and works with fzf 0.44.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/kuwa72/ax/main/install.sh | sh
```

Installs the single-file `axs` script to `~/.local/bin/axs`. Requirements: `python3` and `fzf >= 0.44`. Env overrides: `AXS_BIN_DIR` (install dir), `AXS_REF` (git ref, default `main`). To pin a specific version: `curl -fsSL https://raw.githubusercontent.com/kuwa72/ax/main/install.sh | AXS_REF=v0.2.0 sh`

Or clone and put it on PATH: `export PATH="$HOME/ghq/github.com/kuwa72/ax:$PATH"`

Windows (PowerShell):

```powershell
irm https://raw.githubusercontent.com/kuwa72/ax/main/install.ps1 | iex
```

Installs `axs` plus `axs.ps1`/`axs.cmd` shims to `%USERPROFILE%\.local\bin`, because Windows cannot execute an extension-less Python script directly (there is no shebang support). PowerShell resolves `axs` to the `.ps1` shim, which keeps the picker in the current console window even inside terminal multiplexers; the `.cmd` shim remains for cmd.exe. Requires `python` and `fzf` on `PATH`.

The command was previously named `ax`, which collides with [yusukebe/ax](https://github.com/yusukebe/ax) (the "AI-era curl"). It is now `axs`. If you installed the old version, remove `~/.local/bin/ax` and the old state dirs (`~/.cache/ax`, `~/.local/share/ax`) after installing; config now lives in `~/.config/axs/config.toml`.

## Usage

```sh
axs                         # fzf picker (enter=resume ctrl-g=body search ctrl-d=delete)
axs list [--json] [--agent NAME] [--limit N] [--no-cache] [--grep QUERY] [--regex]
axs grep <query> [--agent NAME] [--limit N] [--regex]   # cross-agent body search -> fzf -> resume
axs preview <agent> <id> [--json] [--lines N]
axs stats [--json] [--days N] [--top N]   # usage stats: per-agent counts, daily activity, top cwd
axs resume <agent> <id>
axs rm <agent> <id> [--yes] [--hard]   # delete a session (devin/codex/goose/opencode)
axs rename <agent> <id> --name "..."   # change display title (axs local)
axs agents                  # detection status / size / count for each store
```

`--grep` searches conversation bodies with case-insensitive substring matching (Unicode case folding) and appends the hit snippet to the `title` column as `▸ <snippet>`. Add `--regex` to search with a Python regex instead (e.g. `axs grep "refactor.*login" --regex`); an invalid pattern prints a stderr warning and falls back to literal matching. `axs grep <query> [--agent NAME] [--limit N] [--regex]` opens the same search in fzf directly: `--agent` restricts to one provider (unknown names return empty, like `list`), `--limit` overrides the default collect limit of 400, and only positional args form the query (e.g. `axs grep "foo bar" --agent codex` searches `foo bar`). Inside the picker, press `ctrl-g` to switch to body search; in the search result view, `ctrl-g` starts a new search and `ctrl-a` returns to the full list (uses fzf 0.44-compatible `become`). `ctrl-d` deletes the selected session: `axs rm` runs with its own confirmation prompt and the picker restarts afterwards. Deletion is available for devin / codex / goose / opencode; other providers exit with `not supported`.

Add to PATH: `export PATH="$HOME/ghq/github.com/kuwa72/ax:$PATH"`

`axs stats` prints usage statistics from session metadata only (message bodies are never read): a per-agent summary (`agent`, `sessions`, `first`/`last` epoch), daily session counts for the trailing `--days N` days (default 14), and the top `--top N` working directories (default 10). `--json` emits `{"agents": […], "daily": […], "top_cwd": […]}` for scripting. Message counts are not included: the collectors expose session metadata only.

## Configuration (optional)

Write a TOML file to `~/.config/axs/config.toml` (or `$XDG_CONFIG_HOME/axs/config.toml`). Defaults are used if the file does not exist.

```toml
[limits]
max_sessions = 300
preview_lines = 30

[limits.max_sessions]
claude = 100
agy = 50

[limits.preview_lines]
devin = 20

[providers]
disabled = ["agy"]

[providers.aider]
roots = ["~"]   # dirs scanned for .aider.chat.history.md (cwd is always added)

[fzf]
extra_args = ["--bind", "ctrl-a:toggle-preview"]
```

- `limits.max_sessions`: max sessions to load in the list. Overridden by `--limit`.
- `[limits.max_sessions]`: per-provider maximum. Providers not listed use the global value.
- `limits.preview_lines` / `[limits.preview_lines]`: recent turns shown by `preview`. Overridden by `--lines` (priority: CLI `--lines` > config > built-in default).
- `providers.disabled`: hide from `list` / picker. `axs agents` shows them as `disabled (config)`.
- `providers.aider.roots`: scan roots for `.aider.chat.history.md` (aider keeps history per-repo, no central index). Hidden dirs and heavy dirs (node_modules etc.) are pruned; depth is capped at 8.
- `fzf.extra_args`: additional fzf options for picker / grep (fzf 0.44 compatible only).

Invalid values print a stderr warning and fall back to defaults. A config read failure is handled the same way.

## Preview format

`axs preview` prints a chat-style view after the `--- <agent> <id> (<n> msgs)` header.

- Both user and ai turns are left-aligned for readability.
- Each turn is separated by a role-colored header and a left border (`│`).
- Each role header shows a timestamp.
- Body text is word-wrapped to the terminal width (max 80 columns) and preserves original newlines.
- Tool-only rows like `[tool: exec]` / `[tools: name]` are treated as noise and hidden.
- Role colors are auto-enabled on tty and can be forced with `AXS_PREVIEW_COLOR=1` or disabled with `NO_COLOR=1`.
- Width can be fixed with `AXS_PREVIEW_WIDTH`.

`--json` returns `{agent, id, preview}` for machines (no ANSI codes). `--lines N` (a positive integer) temporarily overrides the turn count and also applies to the `preview` string in `--json` output.

## Resume targets

| agent | command |
|---|---|
| claude | `claude --resume <id>` |
| codex | `codex resume <id>` |
| agy | `agy --conversation <id>` |
| opencode | `opencode -s <id>` |
| devin | `devin -r <id>` |
| aider | `aider --restore-chat-history` (in the repo dir; `<id>` is the history file path) |
| goose | `goose session --resume --session-id <id>` |
| omp | `omp --resume <id>` |
| vibe | `vibe --resume <id>` |
| hermes | `hermes --resume <id>` |
| crush | `crush --session <id>` |
| pi | `pi --session <id>` |
| gemini | `gemini --resume <id>` |
| cmdc | `cmdc --session <id>` (unique id prefixes ok) |
| qwen | `qwen --resume <id>` |
| droid | `droid resume <id>` |
| grok | `grok --resume <id>` |
| kimi | `kimi --session <id>` |
| copilot | `copilot --resume <id>` |
| cline | `cline --id <id>` |
| tau | `tau --session <id>` |
| continue | `cn --resume` (most recent only) |
| kilo | `kilo -s <id>` |
| mimo | `mimo -s <id>` |
| codewhale | `codewhale --resume <id>` |
| gptme | `gptme --name <id>` |
| jcode | `jcode --resume <id>` |
| dsh | `dsh --profile headless --session-id <id>` |

## Delete and rename

- `axs rm` confirms the target session exists, then requires a confirmation prompt (or `--yes`). In non-interactive stdin the prompt is interrupted by EOF.
  - devin → `devin rm --force <id>` (permanent delete)
  - codex → `codex archive <id>` (archive by default, restore with `codex unarchive`)
    / `--hard` → `codex delete --force <id>` (permanent delete)
  - goose → `goose session remove --session-id <id>` (run through a PTY; axs answers
    goose's confirm dialog only after axs's own confirmation passed)
  - opencode → `opencode session delete <id>` (also removes child sessions)
  - claude / agy / aider / omp / vibe / hermes / crush / pi / gemini / cmdc / qwen / droid / grok / kimi / copilot / cline / tau / continue / kilo / mimo / codewhale / gptme / jcode / dsh are not supported: exits with non-zero `not supported`. No writes are made to provider stores (files/SQLite).
- `axs rename` does not modify provider stores. It saves an axs-local display-name alias in `~/.local/share/axs/titles.json`. Use `--name ""` to clear. Works for all providers and only affects the `title` column in listings.

## Using from an agent (Agent Skill)

`axs` can be called by the agent itself. To install as a Skill for Claude / Codex / OpenCode:

```bash
# put the axs executable on PATH
export PATH="$HOME/ghq/github.com/kuwa72/ax:$PATH"

# install the skill globally
npx skills add kuwa72/ax --skill axs -g
```

Read-first workflow for the agent:

1. `axs list --json` to fetch candidates
2. Summarize `agent` / `title` / `cwd` / `epoch` and present to the user
3. If needed, `axs preview --json <agent> <id>` to show the body
4. Only run `axs resume <agent> <id>` after the user explicitly approves

JSON schema details are in `.agents/skills/axs/SKILL.md`.

## Data sources (local only)

- claude: `~/.claude/projects/*/*.jsonl`
- codex: `~/.codex/sessions/**/*.jsonl`
- agy: `~/.gemini/antigravity-cli/conversations/*.db` + `history.jsonl` + `brain/*/transcript.jsonl`
- opencode: `~/.local/share/opencode/opencode.db` (read-only, list cache in `~/.cache/axs/`)
- devin: `~/.local/share/devin/cli/sessions.db` + `transcripts/*.json` (read-only; on Windows `%APPDATA%\devin\cli`)
  - If the transcript is missing or thin, tries `devin -r <id> --export`
  - On network failure or missing `devin` binary, reconstructs local history from `sessions.db` `message_nodes`, falling back to the session title
- aider: `**/.aider.chat.history.md` under `[providers.aider] roots` (Markdown; each file may hold multiple `aider chat started` blocks)
- goose: `~/.local/share/goose/sessions/sessions.db` (read-only) + legacy `*.jsonl` in the same dir not shadowed by the db
- omp: `~/.omp/agent/sessions/*/*.jsonl` (256-byte title slot + `type:"session"` header + message entries)
- vibe: `~/.vibe/logs/session/<prefix>_*/{meta.json,messages.jsonl}` (legacy) + `~/.vibe/logs/session/unified/<sid>/{meta.json,journal/*.jsonl}` (vibe 3.x unified-session-store/v1; `save_dir`/`session_prefix` from `~/.vibe/config.toml`)
- hermes: `~/.hermes/state.db` (`$HERMES_HOME` respected; schema columns probed per version)
- crush: `~/.local/share/crush/projects.json` -> each `<data_dir>/crush.db` (read-only; subagent sessions with `parent_session_id` are hidden; on Windows projects.json is read from `%LOCALAPPDATA%\crush`)
- pi: `~/.pi/agent/sessions/<sanitized-cwd>/*.jsonl` (first line holds `id`/`cwd`; title from the first user message)
- gemini: `~/.gemini/tmp/<sha256-of-cwd>/chats/session-*.json` (multiple files per session are deduped; cwd is recovered by hashing candidate project dirs, `?` when unresolved)
- cmdc: `~/.commandcode/projects/<sanitized-cwd>/<uuid>.jsonl` (first `type:"session"` line holds `id`/`cwd`; `*.checkpoints.jsonl`/`*.meta.json` aux files ignored)
- qwen: `~/.qwen/projects/<sanitized-cwd>/chats/<uuid>.jsonl` (records carry `sessionId`/`cwd`/`message.parts[]`; `type:"system"` records ignored)
- droid: `~/.factory/sessions/<sanitized-cwd>/<uuid>.jsonl` (first `type:"session_start"` line holds `id`/`title`/`cwd`; `*.settings.json` aux files ignored; `<system-reminder>` blocks filtered)
- grok: `~/.grok/sessions/<url-encoded-cwd>/<uuid>/{summary.json,chat_history.jsonl}` (summary.json holds `info.id`/`info.cwd`/`generated_title`; user turns read from `<user_query>` payloads)
- kimi: `~/.kimi-code/sessions/wd_<name>_<hash>/session_<uuid>/{state.json,agents/main/wire.jsonl}` (state.json holds `id`/`cwd`/`updatedAt`; only `agent.message.appended` records with `origin.kind:"user"` count as user turns)
- copilot: `~/.copilot/session-state/<uuid>/events.jsonl`
- cline: `~/.cline/data/db/sessions.db` (SQLite) + `~/.cline/data/sessions/<id>/<id>.messages.json`
- tau: `~/.tau/sessions/<sanitized-cwd>/index.jsonl` (metadata) + per-session `.jsonl`
- continue: `~/.continue/sessions/<id>.json` (`history[]`)
- kilo: `~/.local/share/kilo/kilo.db` (opencode-style session/message/part tables)
- mimo: `~/.local/share/mimocode/mimocode.db` (same schema as kilo)
- codewhale: `~/.codewhale/sessions/<id>.json` (`metadata` + `messages[]`)
- gptme: `~/.local/share/gptme/logs/<slug>/conversation.jsonl` (cwd from the log's `config.toml`)
- jcode: `~/.jcode/sessions/session_*.json` (`working_dir` + `messages[]`)
- dsh: `~/.dsh/sessions/<sanitized-cwd>/session-<id>/session.v4.jsonl.zstd` (needs Python >= 3.14 for `compression.zstd`; skipped otherwise) (`session.start` holds `sessionId`/`context.cwd`; `user.message`/`assistant.message` carry `data.content`)

## Limitations

- Body search is case-insensitive substring (Unicode case folding) or, with `--regex`, Python regex; semantic search and persistent indexes are out of scope. JSONL files are pre-checked with mmap; SQLite stores are pre-checked with `LIKE … LIMIT` (regex mode scans all rows of the session instead). Non-ASCII regex patterns skip the mmap prefilter and read every file, since a regex may match the `\uXXXX`-escaped form in ways a raw byte pattern cannot express.
- If one provider fails, `axs` continues with the others and prints a stderr warning.
