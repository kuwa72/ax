# axs — 12エージェント横断セッションピッカー

[![CI](https://github.com/kuwa72/ax/actions/workflows/ci.yml/badge.svg)](https://github.com/kuwa72/ax/actions)

[English version](README.md)

`claude` / `codex` / `agy` (antigravity-cli) / `opencode` / `devin` /
`aider` / `goose` / `omp` (oh-my-pi) / `vibe` (mistral-vibe) / `hermes` (hermes-agent) /
`crush` / `pi` / `gemini` / `cmdc` (command-code) /
`qwen` (qwen-code) / `droid` (factory droid) / `grok` (xAI grok-cli) /
`kimi` (kimi-code) / `copilot` (github copilot cli) /
`cline` / `tau` / `continue` / `kilo` / `mimo` (Xiaomi) / `codewhale` /
`gptme` / `jcode` / `dsh` (DeepSeek Harness) の
過去セッションを1つの fzf/JSON インターフェースで一覧・プレビュー・resume する。

![axs 5エージェント横断セッションピッカーのコンソール操作デモ](images/demo.gif)

既存ツール (ccresume, ccsession, agf, cass, CCHV) はいずれも
12種すべて、特に `devin` をカバーしないため自作。stdlib のみ、fzf 0.44 で動作。

## 使い方

```sh
axs                         # fzf picker (enter=resume ctrl-g=本文検索 ctrl-d=削除)
axs list [--json] [--agent NAME] [--limit N] [--no-cache] [--grep QUERY]
axs grep <query> [--agent NAME] [--limit N]   # 本文横断検索 -> fzf -> resume
axs preview <agent> <id> [--json] [--lines N]
axs resume <agent> <id>
axs rm <agent> <id> [--yes] [--hard]   # セッション削除 (devin/codex/goose/opencode)
axs rename <agent> <id> --name "..."   # 表示名の変更 (axs ローカル)
axs agents                  # 各ストアの検出状態・サイズ・件数
```

`--grep` は会話本文のみを部分一致 (ASCII 大小文字無視) で検索し、
ヒット行を `title` 列に `▸ <snippet>` として付記する。
`axs grep <query> [--agent NAME] [--limit N]` で同じ検索を直接 fzf で開ける:
`--agent` は1プロバイダへの絞り込み (未知名は `list` 同様に空結果)、
`--limit` は収集上限の上書き (既定 400)、query になるのは位置引数のみ
(例: `axs grep "foo bar" --agent codex` は `foo bar` を検索)。picker 内では
`ctrl-g` で本文検索に切替、検索結果画面では `ctrl-g` で再検索・
`ctrl-a` で全一覧に戻る (fzf 0.44 互換の `become` 使用)。
`ctrl-d` で選択中セッションを削除 (`axs rm` が確認プロンプトを出し、
削除後は picker が再起動)。削除は devin / codex / goose / opencode のみ
対応で、他プロバイダは `not supported` で終了する。

## 導入

```sh
curl -fsSL https://raw.githubusercontent.com/kuwa72/ax/main/install.sh | sh
```

単一ファイルの `axs` を `~/.local/bin/axs` にインストール。必要要件: `python3` と `fzf >= 0.44`。環境変数で上書き可: `AXS_BIN_DIR` (インストール先), `AXS_REF` (取得する git ref, 既定 `main`)。特定バージョンを導入する場合: `curl -fsSL https://raw.githubusercontent.com/kuwa72/ax/main/install.sh | AXS_REF=v0.2.0 sh`

git clone して PATH に足す運用も可: `export PATH="$HOME/ghq/github.com/kuwa72/ax:$PATH"`

Windows (PowerShell):

```powershell
irm https://raw.githubusercontent.com/kuwa72/ax/main/install.ps1 | iex
```

`axs` と `axs.ps1`/`axs.cmd` シムを `%USERPROFILE%\.local\bin` に導入する。Windows は shebang 非対応で拡張子なしの Python スクリプトを直接実行できないため、シム経由で起動する。PowerShell では `.ps1` シムが優先され、ターミナルマルチプレクサ内でも picker が同じコンソールに表示される。`.cmd` シムは cmd.exe 用に残る。`python` と `fzf` が PATH にあること。

コマンド名は旧 `ax` から `axs` に変更した。旧名は [yusukebe/ax](https://github.com/yusukebe/ax)（AI 時代の curl）と衝突するため。旧版を導入済みなら、新規導入後に `~/.local/bin/ax` と旧状態ディレクトリ (`~/.cache/ax`, `~/.local/share/ax`) を削除する。設定は `~/.config/axs/config.toml` に移動した。

## 設定ファイル (optional)

`~/.config/axs/config.toml` (または `$XDG_CONFIG_HOME/axs/config.toml`) に
TOML 形式で書く。存在しない場合は既定値が使われる。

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
roots = ["~"]   # .aider.chat.history.md を探す走査ルート (cwd は常に追加)

[fzf]
extra_args = ["--bind", "ctrl-a:toggle-preview"]
```

- `limits.max_sessions`: 一覧で読み込む最大セッション数。`--limit` で上書き可。
- `[limits.max_sessions]`: プロバイダ別の最大数。指定がないプロバイダはグローバル値を使う。
- `limits.preview_lines` / `[limits.preview_lines]`: `preview` で表示する直近ターン数。`--lines` で上書き可 (優先順位: CLI `--lines` > config > 組み込み既定値)。
- `providers.disabled`: 一覧・picker から除外するプロバイダ。`axs agents` では `disabled (config)` と表示される。
- `providers.aider.roots`: `.aider.chat.history.md` の走査ルート (aider は repo ごとに履歴を持ち中央インデックスがない)。隠しdir・node_modules 等は prune、深さは 8 まで。
- `fzf.extra_args`: picker / grep の fzf 引数に追加するオプション (fzf 0.44 互換のみ)。

無効な値は stderr に警告を出し、既定値で続行する。設定ファイルの読み込み失敗時も同様。

## preview 形式

`axs preview` は `--- <agent> <id> (<n> msgs)` ヘッダに続き、チャット形式で
ターンを表示する。

- user / ai どちらも左寄せで読みやすい
- 各ターンは role 色のヘッダー + 左枠線 (`│`) で視覚的に区切る
- 各ロールヘッダにはタイムスタンプを表示
- 本文は単語区切りで端末幅 (最大 80 桁) に折り返され、元の改行は保持
- `[tool: exec]` / `[tools: name]` のような tool 行は非情報とみなし非表示
- role 色は環境・tty に応じて自動 ON (`AXS_PREVIEW_COLOR=1` / `NO_COLOR=1`)
- 幅は `AXS_PREVIEW_WIDTH` で固定可能

`--json` は機械用に `{agent, id, preview}` を返す（ANSI コードなし）。`--lines N`（正整数）で表示ターン数を一時的に上書きでき、`--json` 出力の `preview` 文字列にも反映される。

## resume 先

| agent | command |
|---|---|
| claude | `claude --resume <id>` |
| codex | `codex resume <id>` |
| agy | `agy --conversation <id>` |
| opencode | `opencode -s <id>` |
| devin | `devin -r <id>` |
| aider | `aider --restore-chat-history` (repo ディレクトリで実行。`<id>` は履歴ファイルのパス) |
| goose | `goose session --resume --session-id <id>` |
| omp | `omp --resume <id>` |
| vibe | `vibe --resume <id>` |
| hermes | `hermes --resume <id>` |
| crush | `crush --session <id>` |
| pi | `pi --session <id>` |
| gemini | `gemini --resume <id>` |
| cmdc | `cmdc --session <id>` (先頭一致の短縮IDも可) |
| qwen | `qwen --resume <id>` |
| droid | `droid resume <id>` |
| grok | `grok --resume <id>` |
| kimi | `kimi --session <id>` |
| copilot | `copilot --resume <id>` |
| cline | `cline --id <id>` |
| tau | `tau --session <id>` |
| continue | `cn --resume` (直近のみ) |
| kilo | `kilo -s <id>` |
| mimo | `mimo -s <id>` |
| codewhale | `codewhale --resume <id>` |
| gptme | `gptme --name <id>` |
| jcode | `jcode --resume <id>` |
| dsh | `dsh --profile headless --session-id <id>` |

## 削除・リネーム

- `axs rm` は対象セッションが一覧に存在するか確認した上で、確認プロンプト
  (または `--yes`) を必須とする。非対話 stdin ではプロンプトが EOF で中断される。
  - devin → `devin rm --force <id>` (完全削除)
  - codex → `codex archive <id>` (既定はアーカイブ、`codex unarchive` で復元可)
    / `--hard` で `codex delete --force <id>` (完全削除)
  - goose → `goose session remove --session-id <id>` (PTY 経由で実行し、
    axs の確認通過後に goose 側の確認ダイアログへ自動応答する)
  - opencode → `opencode session delete <id>` (子セッションも削除)
  - claude / agy / aider / omp / vibe / hermes / crush / pi / gemini / cmdc / qwen / droid / grok / kimi / copilot / cline / tau / continue / kilo / mimo / codewhale / gptme / jcode / dsh は未対応: `not supported` で終了コード非0。
    プロバイダのストア (ファイル/SQLite) には一切書き込まない。
- `axs rename` はプロバイダのストアを変更せず、axs 側の表示名エイリアスを
  `~/.local/share/axs/titles.json` に保存する。`--name ""` で解除。
  全プロバイダで利用可。一覧の title 列のみに反映される。

## エージェントから使う (Agent Skill)

`axs` はエージェント自身から呼び出せる。Claude / Codex / OpenCode 等で Skill として導入するには：

```bash
# axs 実行ファイルを PATH に置く
export PATH="$HOME/ghq/github.com/kuwa72/ax:$PATH"

# Skill を全エージェントに導入
npx skills add kuwa72/ax --skill axs -g
```

エージェントの read-first ワークフロー：

1. `axs list --json` で候補を取得
2. `agent` / `title` / `cwd` / `epoch` を要約してユーザーに提示
3. 必要があれば `axs preview --json <agent> <id>` で本文確認
4. ユーザー承認後にのみ `axs resume <agent> <id>` を実行

JSON スキーマ詳細は `.agents/skills/axs/SKILL.md` を参照。

## データ源 (ローカルのみ)

- claude: `~/.claude/projects/*/*.jsonl`
- codex: `~/.codex/sessions/**/*.jsonl`
- agy: `~/.gemini/antigravity-cli/conversations/*.db` + `history.jsonl` + `brain/*/transcript.jsonl`
- opencode: `~/.local/share/opencode/opencode.db` (read-only, list cache in `~/.cache/axs/`)
- devin: `~/.local/share/devin/cli/sessions.db` + `transcripts/*.json` (read-only。Windows では `%APPDATA%\devin\cli`)
  - transcript が無い/薄い場合は `devin -r <id> --export` による取得を試行
  - ネットワーク失敗・`devin` 不在時は `sessions.db` の `message_nodes` 経由でローカル履歴を再構成し、最終的にタイトルでフォールバック
- aider: `[providers.aider] roots` 配下の `**/.aider.chat.history.md` (Markdown。1ファイルに複数 `aider chat started` ブロックを含みうる)
- goose: `~/.local/share/goose/sessions/sessions.db` (read-only) + db に取り込まれていない旧形式 `*.jsonl`
- omp: `~/.omp/agent/sessions/*/*.jsonl` (256B title slot + `type:"session"` ヘッダ + message エントリ)
- vibe: `~/.vibe/logs/session/<prefix>_*/{meta.json,messages.jsonl}` (旧形式) + `~/.vibe/logs/session/unified/<sid>/{meta.json,journal/*.jsonl}` (vibe 3.x unified-session-store/v1。`save_dir`/`session_prefix` は `~/.vibe/config.toml` を参照)
- hermes: `~/.hermes/state.db` (`$HERMES_HOME` 優先。列はバージョン差を吸収するため PRAGMA で検出)
- crush: `~/.local/share/crush/projects.json` → 各 `<data_dir>/crush.db` (read-only。`parent_session_id` がある子セッションは非表示。Windows では projects.json を `%LOCALAPPDATA%\crush` から読む)
- pi: `~/.pi/agent/sessions/<sanitized-cwd>/*.jsonl` (先頭行に `id`/`cwd`。タイトルは最初の user メッセージ)
- gemini: `~/.gemini/tmp/<sha256-of-cwd>/chats/session-*.json` (同一 sessionId の複数ファイルは最新のみ。cwd は候補ディレクトリのハッシュで逆引き、解決不能時は `?`)
- cmdc: `~/.commandcode/projects/<sanitized-cwd>/<uuid>.jsonl` (先頭 `type:"session"` 行に `id`/`cwd`。`*.checkpoints.jsonl`/`*.meta.json` は除外)
- qwen: `~/.qwen/projects/<sanitized-cwd>/chats/<uuid>.jsonl` (各レコードが `sessionId`/`cwd`/`message.parts[]` を持つ。`type:"system"` は除外)
- droid: `~/.factory/sessions/<sanitized-cwd>/<uuid>.jsonl` (先頭 `type:"session_start"` 行に `id`/`title`/`cwd`。`*.settings.json` は除外。`<system-reminder>` ブロックは非表示)
- grok: `~/.grok/sessions/<url-encoded-cwd>/<uuid>/{summary.json,chat_history.jsonl}` (summary.json に `info.id`/`info.cwd`/`generated_title`。user ターンは `<user_query>` の中身のみ)
- kimi: `~/.kimi-code/sessions/wd_<name>_<hash>/session_<uuid>/{state.json,agents/main/wire.jsonl}` (state.json に `id`/`cwd`/`updatedAt`。`agent.message.appended` かつ `origin.kind:"user"` のみ user ターン)
- copilot: `~/.copilot/session-state/<uuid>/events.jsonl`
- cline: `~/.cline/data/db/sessions.db` (SQLite) + `~/.cline/data/sessions/<id>/<id>.messages.json`
- tau: `~/.tau/sessions/<sanitized-cwd>/index.jsonl` (メタデータ) + セッション別 `.jsonl`
- continue: `~/.continue/sessions/<id>.json` (`history[]`)
- kilo: `~/.local/share/kilo/kilo.db` (opencode 系 session/message/part)
- mimo: `~/.local/share/mimocode/mimocode.db` (kilo と同スキーマ)
- codewhale: `~/.codewhale/sessions/<id>.json` (`metadata` + `messages[]`)
- gptme: `~/.local/share/gptme/logs/<slug>/conversation.jsonl` (cwd は同ディレクトリの `config.toml`)
- jcode: `~/.jcode/sessions/session_*.json` (`working_dir` + `messages[]`)
- dsh: `~/.dsh/sessions/<sanitized-cwd>/session-<id>/session.v4.jsonl.zstd` (Python 3.14+ の `compression.zstd` が必要。無い環境ではスキップ) (`session.start` に `sessionId`/`context.cwd`。`user.message`/`assistant.message` が `data.content` を持つ)

## 制限

- 本文検索は Unicode 大文字小文字無視の部分一致、または `--regex` での Python 正規表現
  (セマンティック検索・常駐インデックスはスコープ外)。
  JSONL は mmap で事前判定、SQLite 系は `LIKE … LIMIT` で側スキャン (正規表現モードはセッション全行を走査)
- 1プロバイダ異常時は stderr 警告 + 他は継続
