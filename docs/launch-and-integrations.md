# Launch, model switching, voice input, and lark-bridge integration

Personal fork notes. Swift is kept as the UI/framework; model/provider logic,
transcript lookup, and integration conventions live in external scripts and
config files under `~/.private` / `~/.lark-channel`.

## 1. Launch Profiles and model switching

ClaudeHub's Launch Profiles live in UserDefaults (`be.optimize.claudehub`):

- `launchProfiles` — `Name = command` lines (`Claude → Edit Launch Commands…`)
- `defaultLaunchProfile` — `Claude → Launch With` picker
- `sessionLaunchProfiles` — per-session remembered profile (set when a session
  is opened/created with an explicit profile)

Current profiles:

```
Auto = run-claude
dsv4-flash = run-claude --ext-model deepseek-flash
dsv4-pro = run-claude --ext-model deepseek-v4-pro
claude-code = run-claude --ext-model opus
```

Semantics:

- **New session** uses the selected profile's command; no `--ext-*` flags means
  native Claude.
- **Resume** (`--resume <id>` appended by `TerminalManager.launchLine`):
  - `Auto = run-claude` (no `--ext-*`, first profile so shown as the
    default): `run-claude` reads the session's last model from the transcript
    and uses the matching provider/model;
  - an explicit profile (`Resume With → ...`) passes `--ext-model`/`--ext-provider`
    and overrides the historical model, so it can switch DeepSeek ↔ Claude. On
    an already-open tab, `Resume With` relaunches the tab. It is in the
    right-click menu of both the sidebar row and the tab itself; from the tab it
    restarts that exact tab in place (`TabsModel.resume(tabID:with:)`).
- Only these two moments switch the model: resuming in ClaudeHub and taking over
  a tmux session (same `openSession` -> `run-claude --resume` path).
- `Claude → Launch With` only changes the default for new sessions; it does not
  affect an open tab or an existing session.
- Normal sidebar open / default resume / tmux takeover always uses the `Auto`
  (`run-claude`) profile: it follows the session's last transcript model, with
  native Claude (`--model opus`) as the fallback when no model is recorded.
  `sessionLaunchProfiles` no longer overrides a normal open; only an explicit
  `Resume With` choice switches models.
- Restored tabs at launch also resume on `Auto`; the saved profile is kept only
  as a tab id/account artifact, not as a forced model.

## 2. External scripts (private repo)

| path | role |
|---|---|
| `~/.private/files/bin/run-claude` | executable zsh wrapper: model/provider selection, resume auto-detection |
| `~/.private/files/bin/claude-session-models` | batch model lookup + badge/label classification (Python 3) |
| `~/.private/files/dev.rc` | `claude-thirdparty-env`, `_claude_session_id`, `claude-session-model`, `run-claude-resume`, quota wrappers; sourced by `~/.shrc` |
| `~/.private/project/pyscript/utils/claude-quota.py` | Claude subscription quota (Keychain credentials -> OAuth usage) |
| `~/.private/files/bin/claude-session-mv` | move a transcript to another project dir |

### `run-claude`

```
run-claude [--ext-model <model>] [--ext-provider <provider>] [claude args...]
```

Custom flags use the uncommon `--ext-` prefix so normal claude args (including
`--model`) pass through untouched. Flags are parsed anywhere in argv.

- `--ext-model`: `flash` / `pro` / `deepseek-flash` / `deepseek-v4-pro` /
  `deepseek-ai/*` / `~deepseek/*` / `claude` (native, mapped to `--model opus`) /
  `opus` / `sonnet` / `fable` / `claude-<model>` / arbitrary native model name
- `--ext-provider`: `deepseek` / `siliconflow` / `siliconflow-cn` / `openrouter`
- **Explicit override**: if either flag is given, it applies to new sessions and
  resume alike (how model switching works).
- **No ext flags on resume**: `claude-session-model <id>` returns the last
  main-loop assistant model; mapping:
  - `deepseek-flash` -> deepseek target, flash
  - `deepseek-v4-pro` -> deepseek target, pro
  - `deepseek-ai/*` -> siliconflow, flash
  - `~deepseek/*` -> openrouter, flash
  - `claude-*` -> native `claude --model <model>`
  - unknown -> caller's default (native claude)
- DeepSeek targets run `env ANTHROPIC_BASE_URL=... ANTHROPIC_AUTH_TOKEN=...
  ANTHROPIC_MODEL=<main> ANTHROPIC_DEFAULT_*_MODEL=... claude --model <main> ...`;
  keys come from `~/.shrc`/`dev.rc`. Passing `--model` explicitly matters on
  resume: a resumed Claude Code session can otherwise keep the previously
  selected model (e.g. switching from Opus to DeepSeek still used Opus on the
  first resume).
- Native claude runs `claude --dangerously-skip-permissions --model <m> ...`.
  An explicit native switch always passes `--model` (e.g. `opus`); even the
  default native path passes `--model opus` unless the caller already passed a
  `--model`, so a stale third-party model remembered by Claude Code or
  `/model`'s saved default in `~/.claude/settings.json` cannot leak in.
- The script sources `~/.shrc` itself (it is executable and on `PATH` after
  `~/.shrc`); it no longer depends on shell functions from the interactive
  shell. Old `run-celerdata-claude` / `run-claude-deepseek-v4` aliases were
  removed.

### `claude-session-models`

```
claude-session-models [session-id...]
```

- No args: scans `~/.claude/projects/*/*.jsonl`; args: only those exact UUIDs.
- Output: `id<TAB>model<TAB>badge<TAB>label`.
- Live process wins: for a running session, `ps eww` reads `ANTHROPIC_MODEL` or
  `--model` from the claude process (found via `~/.claude/sessions/*.json` and
  by scanning `ps` for `claude ... --resume <id>` / `--session-id <id>`).
  Rationale: a resumed process can switch model at launch while the transcript
  still holds the previous answer's model, and the session registry file can
  lag the launch by ~15 s.
- Otherwise falls back to the last non-sidechain assistant `message.model` in
  the transcript (excludes `<synthetic>`).
- Classification (editable here, no Swift rebuild): DeepSeek + `pro` -> `DP`;
  other DeepSeek -> `DF`; everything else -> `CL`.
- `dev.rc`'s `claude-session-model <id|prefix|name>` resolves the id then calls
  this script (single implementation).

### `run-claude-resume`

Dev-only convenience in `dev.rc`: resolves `<uuid|prefix|online name>`, reads
session name, prints `resume <id> (model: ...)`, then calls
`run-claude --resume <id> [--name ...] [args...]`.

## 3. ClaudeHub display and refresh

- Tab chip prefers the actual model badge (`store.session(withID:)`,
  `DF`/`DP`/`CL` from `claude-session-models`); the launch profile's badge
  (`LaunchProfile.badge`) is only the fallback. Help shows model label + profile
  name and command.
- Sidebar badge (`AgentTag`) uses `modelBadge`/`modelLabel` from
  `claude-session-models` (set in `SessionStore.scan` via
  `externalModelInfo()`); Swift transcript parsing is only a fallback when the
  script is absent.
- `SessionStore` FSEvents watches both `~/.claude/projects` and
  `~/.claude/sessions` (2 s coalesce). After a `Resume With` relaunch,
  `ContentView.openInHub` also schedules refreshes at 0.8 s and 2.5 s.
- Sidebar badge may lag until the refreshed scan; live process lookup makes it
  reflect a model switch before the first reply.
- Relaunch / `Resume With` force-kills the old process group
  (`ChildReaper.terminate(force: true)`) before starting the new claude on the
  same session, so the old process cannot win the session or model. A cached
  terminal is only reused when it was launched with the same profile; closed
  tabs are ignored by `TerminalHostView` (`isLive`) so a disappearing view
  cannot recreate a zombie terminal.
- Switch diagnostics are off by default; enable with `CLAUDEHUB_DEBUG_SWITCH=1`
  or `touch /tmp/claudehub-debug-switch` (Swift + `run-claude` log to
  `/tmp/claudehub-switch.log`), and remove/delete to turn off.

## 4. Voice input

Settings under `Claude` menu: **Live text** (`Local (macOS)` or
`OpenAI Realtime (gpt-realtime-whisper)`) and **Transcribe model**
(`None`, `OpenAI (gpt-transcribe)`, `DeepSeek ASR`, or
`Local Qwen3-ASR (Ollama)`). `None` skips the final pass. A separate **Polish transcribe** picker
(`None` or `gemma3:4b`) optionally runs a strict correction/formatting pass
with local Ollama for any final provider (OpenAI, DeepSeek, or Qwen3-ASR);
if Ollama/the model is unavailable, the raw transcript is kept.

- Trigger: `⌃⌘M` globally (Carbon hot key), double-tap `Fn` (needs
  Accessibility), toolbar mic, or floating mark at the focused terminal's
  bottom-left. Recording HUD is drawn in the terminal pane (focused pane, local
  target) or a borderless click-through `NSPanel` (external target).
- Local live text: `SFSpeechRecognizer` on-device, partials segmented across
  pauses with normalized overlap dedup (see `LocalSpeechPreview`).
- OpenAI Realtime live text: WebSocket `wss://api.openai.com/v1/realtime?intent=transcription`,
  `gpt-realtime-whisper`, `delay: low`, `turn_detection: null`; audio is 24 kHz
  16-bit mono PCM in 100 ms-ish chunks; commit on stop for the final transcript.
- Final pass: audio is always written to a temp 24 kHz 16-bit WAV
  (`AudioFileWriter`, streaming, long recordings stay out of memory).
  - OpenAI: `POST /v1/audio/transcriptions`, `model=gpt-transcribe`, no forced
    language (auto zh/en), 3 network/5xx retries.
  - DeepSeek: `POST https://api.deepseek.com/v1/tools/asr`, multipart `file`,
    auto language, 120 s / 8 MiB limit — WAV is split at 110 s chunks and joined.
  - Local Ollama: resamples the take to 16 kHz mono WAV, splits long audio
    around pauses into <=45 s chunks, sends each to Ollama `/api/chat`
    (`frozenlab/qwen3-asr:1.7b`, audio in `images`) and strips the
    `language ...<asr_text>` prefix.
  - Polish (any final provider): sends the final text to Ollama `gemma3:4b`
    to fix ASR errors/terms and remove filler/repeated phrases while preserving
    meaning and language.
    Requires Ollama running and `ollama pull frozenlab/qwen3-asr:1.7b`
    (plus `gemma3:4b` for polish).
  - Keys: `OPENAI_API_KEY`, `DEEPSEEK_API_KEY` read from env or `~/.shrc`/`dev.rc`.
- Delivery: text goes into the focused terminal prompt (ClaudeHub) or pasted
  into the frontmost app via clipboard + synthetic `⌘V` (needs Accessibility;
  original clipboard restored after 0.5 s; paste failure copies text to
  clipboard and prompts).
- With `OpenAI Realtime` live text + final pass on: realtime text is inserted
  first (provisional); when final pass succeeds it is replaced (backspaces in
  ClaudeHub prompt or external app); if final fails/times out a notice is shown
  and the live text is kept. Local live text is only preview; final pass result
  is inserted when it succeeds, otherwise fallback live text + notice.
- Failure/timeout fallback: `gpt-transcribe`/DeepSeek retry 3x; timeout is
  `max(10, min(30, 6 + duration * 0.2))` s.

## 5. lark-bridge integration (tmux etc.)

Repo: `~/repo/lark-coding-agent-bridge`; scripts: `~/.private/files/skills/lark-bridge-spawn`.

- **Interactive launcher hook**: `~/.lark-channel/claude-command` (env
  `LARK_BRIDGE_CLAUDE_COMMAND` overrides), same comment/prefix style as
  `relay-command`. Current content:
  ```
  $HOME/.private/files/bin/run-claude
  ```
  Args (`--resume <id> --name <name> --permission-mode bypassPermissions`, spawn
  prompt, etc.) are appended. Missing hook falls back to plain `claude`.
  - `src/attach/tmux-claude.ts` `readClaudeCommand()` reads it;
  - `revive.ts` does not pass `--model`/`--ext-model` when the hook is used — the
    model is chosen by `run-claude` from the transcript; fallback native claude
    only adds `--model` for `claude-*` transcript models;
  - `spawn.ts` / `lark-spawn.sh` use the same hook.
- **Courier (one-shot `claude -p`)**: `~/.lark-channel/relay-command` (env
  `LARK_BRIDGE_RELAY_COMMAND`), read on every relay. Current content:
  ```
  $HOME/.private/files/bin/run-claude --ext-model deepseek-flash
  ```
- **tmux conventions**:
  - session name: env `LARK_BRIDGE_TMUX_SESSION`, default `claudehub`;
  - window option `@claude_session_id=<uuid>` is what ClaudeHub reads
    (`TmuxSessions.swift`); window name is sanitized branch;
  - ClaudeHub does not depend on the tmux session name. On takeover it finds the
    window by option (fallback: pid ancestry from `~/.claude/sessions/*.json`),
    kills the window with `kill-window`, waits until the claude process is gone,
    then resumes in a ClaudeHub tab (own ClaudeHub processes are filtered out;
    remaining external occupants trigger the "Session is running elsewhere" /
    "Stop and Resume Here" alert, listing all pids).
- **Worktrees**: default `<repo>/.claude/worktrees/<branch with / replaced by ->`
  (e.g. `~/repo/CelerData/.claude/worktrees/ryan-p1-fixes`), matching the
  `CLAUDE.md` convention.
- `~/.claude/sessions/*.json` is the live process registry (sessionId, pid,
  cwd, name); Claude Code may write it ~15 s after launch, which is why
  `claude-session-models` also scans `ps` command lines.

### ClaudeHub control socket

Lets lark-bridge deliver a Feishu message as the user's own input (transcript
`origin: human`) to a session in an embedded terminal, where tmux cannot reach.
Code: `ControlServer.swift`, `TerminalManager.submitMessage`.

- **Off by default**: `Claude → Accept Input from Other Apps (lark-bridge)`
  (`controlSocketEnabled`). Any process of this user, other Claude sessions
  included, can then send messages a session cannot tell from the user's.
- `~/.claude-hub/control.sock` (folder 0700, socket 0600, same uid only;
  `CLAUDEHUB_CONTROL_SOCKET` overrides). One JSON object per line each way; `id`
  is echoed.
- `{"id":1,"method":"list"}` -> `sessions: [{sessionId, tabId, title, cwd, activity}]`
- `{"id":2,"method":"inject","params":{"sessionId":"<uuid>","text":"..."}}` ->
  `{"ok":true,"submitted":true,"queued":bool,"tabId"}` (`queued`: Claude was
  working, and takes it up when it can) or `{"ok":false,"retryable":bool,"reason"}`:

| reason | retryable | meaning |
|---|---|---|
| `prompt-not-empty` | yes | user's draft, or a permission question / menu |
| `no-prompt`, `busy` | yes | still starting / another message going in |
| `no-tab`, `not-running`, `dead` | no | nothing to type into: use another route |
| `not-echoed`, `not-submitted` | no | text may be left in the prompt or sent: do **not** resend |
| `empty`, `bad-request`, `unknown-method` | no | caller's mistake |

- Return is pressed only after the text shows in the prompt, so it cannot answer
  a permission question that pops up. Claude Code's grey suggestion counts as empty.
- Long text (dozens of lines) reaches Claude wrapped as pasted content.

## 6. Quota display

- Sidebar rows come from `run-claude-quota --json`, `run-codex-quota --json`,
  `run-deepseek-quota --json` (configured in `Claude → Quota Commands…`).
- A failed command shows a red `✕` on the row; hovering shows
  `<Provider> quota failed: <reason>`.
- `claude-quota.py` prefers the Keychain item
  `Claude Code-credentials` with `-a $USER` (newer Claude Code leaves an older
  `acct=unknown` item with empty tokens / `loginEnded: time_limit`), then the
  generic item / `~/.claude/.credentials.json`.

## 7. Build, signing, permissions

- `./build_app.sh --install` builds release and installs `/Applications/ClaudeHub.app`
  (use `--beta` for the beta bundle).
- If a trusted local codesigning identity **`ClaudeHub Local Signing`** exists
  in the login Keychain, `build_app.sh` signs the app (and bundled `zoe`) with
  it; otherwise falls back to ad-hoc. Ad-hoc signatures change cdhash each
  build, which makes macOS re-ask TCC permissions (microphone, Accessibility,
  Speech, notifications) every rebuild; the stable cert keeps grants across
  rebuilds.
- Voice input permissions: Microphone, Speech Recognition (local preview),
  Accessibility (global hotkey via Fn, paste/keyboard injection), and
  Input Monitoring not required.
