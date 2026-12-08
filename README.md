<div align="center">

# Botty

**Your Omarchy bar widget for agentic work.** Instant screen awareness, file and voice context, model switching and persistent memory — chat with Hermes, OMP, OpenCode, Pi, Claude Code or Codex without leaving your top bar.

[![License: MIT](https://img.shields.io/github/license/meviusisback/botty)](LICENSE)
![Linux](https://img.shields.io/badge/linux-supported-1793d1)

![Botty in the top bar](preview.png)

![Botty feature overview](infographic.png)

</div>

## Why it exists

The loop is always the same: **read** what's on screen, **decide** what to ask, **delegate** to the right agent. Botty keeps all three in one bar widget — no terminal juggling, no pasting screenshots, no losing the thread while the model thinks.

| Read | Decide | Delegate |
|---|---|---|
| Ambient Hyprland window capture attached as visual context | Status-aware bar icon: ready, thinking, waiting, error | Hermes, OMP, OpenCode, Pi, Claude Code or Codex engines, switchable in Settings |
| Universal `+` attachments: code, docs, media, clipboard screenshots | Model catalog restricted to providers you have credentials for (Claude Code and Codex list their own fixed provider sets) | Sandbox Mode with proposal-gated writes and one explicit approval per execution |
| Persistent memory tab with single-click deletion | Voice dictation via local Whisper (`voxtype`) | Desktop automation actions: terminal, files, Hyprland, system apps |

## What it does

- **Native Omarchy bar widget.** Status-aware icon: steady panda when ready/done, pulsing spinner while thinking, amber prompt indicator, urgent red on error.
- **Ambient visual screen awareness.** Captures active Hyprland windows and attaches screenshots directly for multimodal models — no raw OCR dump clutter.
- **Universal file and context attachments (`+`).** One button for code files, documents and media; the file chooser floats centered without disturbing your tiling layout. Right-click `+` to attach a clipboard screenshot instantly.
- **Voice dictation.** Record with PipeWire and transcribe locally via `voxtype` (Whisper).
- **Multi-agent and model switching.** Toggle between **Hermes Agent (Botty)**, **OMP**, **OpenCode**, **Pi**, **Claude Code** and **OpenAI Codex**. The model catalog shows only providers you actually have credentials for, not every provider an agent knows about:
  - **Hermes** — credentials in `~/.hermes/profiles/botty/auth.json` (or `~/.hermes/auth.json`), API keys in either `.env`, and `ollama` when its `config.yaml` has an `ollama:` section. The profile and global model caches supply the model lists for those providers.
  - **OMP** — providers with a live credential in `~/.omp/agent/agent.db`, plus custom providers in `models.yml` whose `apiKey` names an environment variable that is set for the widget (a literal key written in that file is not read). Its `model_cache` table is only a catalogue.
  - **OpenCode** — providers configured in `~/.config/opencode/opencode.json` or authenticated in `~/.local/share/opencode/auth.json`; models come from `~/.cache/opencode/models.json`.
  - **Pi** — authenticated providers from `~/.pi/agent/auth.json`; models come from `~/.pi/agent/models-store.json`, with the default from `settings.json`.
  - **Claude Code / Codex** — their fixed provider lists.
- **Continuous learning and memory.** Single-click memory deletion from the Memories tab; AES-256 encrypted local vault backup (owner-only `0600`/`0700` permissions are the real protection — sources stay plaintext on disk).
- **Desktop automation actions.** Runs terminal commands, manages files, and interacts with Hyprland and system apps.

## Install

1. Create the Hermes profile Botty drives — every engine is listed in Settings, but a Hermes ask needs both the `hermes` binary on `PATH` and this profile, so create it before the first request:

```bash
hermes profile create botty
```

Install the engine's own tools (`hermes`, plus `ffmpeg`, `grim`, `wl-clipboard`, `openssl`) and, for voice dictation, `voxtype` with a local Whisper model.

2. Install the plugin:

```bash
omarchy plugin add https://github.com/meviusisback/botty --enable
```

3. Add keybinds to your Hyprland bindings file (e.g. `~/.config/hypr/bindings.lua`) and floating file-dialog rules to `~/.config/hypr/hyprland.lua` (see Usage), then:

```bash
hyprctl reload
omarchy restart shell
```

## Usage

| Key | Does |
|---|---|
| `SUPER + A` | Toggle Botty — opens/closes the widget and auto-focuses the chat input |
| `SUPER + SHIFT + A` | Ask with window context — attaches the active window's app, title and folder as text (no screenshot), opens Botty focused |

Bindings (add to `~/.config/hypr/bindings.lua`):

```lua
o.bind("SUPER + A", "Toggle Botty", "omarchy-shell -q meviusisback.botty toggle")
o.bind("SUPER + SHIFT + A", "Botty with window context", "omarchy-shell -q meviusisback.botty situationContext")
```

**Desktop Context (`--situation`) is a widget-only flow.** The highlighted text is read once, when the user chooses to include it, and bound to a capture id; Send submits that captured value, never a fresh read. A bare `ask --situation` from a script (no staged snapshot on stdin) is therefore refused with a visible message — the backend will not silently read whatever happens to be highlighted at Send time. Scripts that want the situation envelope without a selection can call `situation-context` directly.

**Trust model of the capture binding.** The capture id attests that this backend minted a capture over that text — nothing more. Any local process that can drive the backend's stdin can mint a capture over whatever is currently highlighted, and any process that can write the ledger directory can forge a capture file; a peer that can do either can also send a prompt directly, so the binding adds transport integrity, not a new privilege boundary. The ledger lives under `$XDG_RUNTIME_DIR/meviusisback.botty/selection_captures` (per-user tmpfs, 0700, cleared at logout); when `XDG_RUNTIME_DIR` is unusable it falls back to `~/.local/share/botty/selection_captures`, where the captured screen text touches disk briefly — a privacy step down from memory-only that the fallback makes necessary, and the situation-context payload names which location was used (`capture_store`). Capture files are owner-only (0600), single-use (unlinked on the first successful Send), and expire after two minutes (enforced on both the prune and the consume).

Floating file dialogs (add to `~/.config/hypr/hyprland.lua`):

```lua
o.window({ title = ".*Attach File.*" }, { float = true, center = true, size = { 740, 500 }, stay_focused = true })
o.window({ title = ".*(Open File|Select File|Choose File|Open Folder|Save File).*" }, { float = true, center = true, size = { 740, 500 }, stay_focused = true })
o.window("xdg-desktop-portal.*", { float = true, center = true, size = { 740, 500 } })
```

Long-running requests get **600 seconds** by default before a timeout is reported. Override it in `~/.local/share/botty/config.json` (other keys may sit alongside it):

```json
{
  "request_timeout_seconds": 900
}
```

## Requirements

| Dependency | Purpose |
|---|---|
| Omarchy (Hyprland + Quickshell shell) | The host desktop this widget runs in |
| [`hermes`](https://github.com/NousResearch/hermes-agent) CLI | The agent engine behind the default profile |
| A Hermes profile named `botty` (`hermes profile create botty`) | Botty's agent profile, memory, and skills |
| `grim` | Screenshot capture for visual screen context |
| `wl-clipboard` (`wl-copy`/`wl-paste`) | Clipboard image attach and copy-out |
| `openssl` | AES-256 vault backup |
| `ffmpeg` (PulseAudio/PipeWire input) | Voice dictation recording |

Optional engines (switch in Settings): `omp`, `opencode`, `pi`, `claude`, `codex`. Optional voice: [`voxtype`](https://github.com/NousResearch/voxtype) with a local Whisper model. Non-Omarchy Hyprland setups work if the binaries exist, but notifications and summons rely on Omarchy's shell helpers (`omarchy-shell`, `omarchy-notification-send`).

Requires Omarchy 4.6.0 or newer. The panel binds the shell's `warning` palette role for
states that need your decision; that role does not exist on older shells, so those
indicators render without a colour instead of in the wrong one.

## Configuration

Widget settings (Omarchy plugin settings UI, defaults from `manifest.json`):

| Key | Type | Default | Notes |
|---|---|---|---|
| `refreshIntervalSec` | integer 1–30 | `2` | Seconds between status polls while the agent is working (off otherwise) |
| `barDisplay` | `Icon` / `Status` / `Compact` | `Icon` | Glyph only; a short snippet of the last request (or `APPROVE` while a card is waiting); or the bare status word |
| `showStatusInBar` | boolean | `true` | Status colour and the activity dot on the bar icon |

Agent request timeout lives in `~/.local/share/botty/config.json` as `request_timeout_seconds` (positive seconds, default `600`; invalid values fall back to the default).

## How it works

**Sandbox Mode (Hermes engine) is technically enforced, with one explicit human-approved execution window — and that enforcement depends on the profile's own approval gate (`approvals.single_query_mode`, `approvals.mode`, `command_allowlist`); when that config weakens the gate, Botty says so instead of claiming a boundary it cannot enforce.** Sandboxed runs launch `hermes` without `--yolo`, so Hermes's own approval gate applies; when a task needs writes, the agent proposes concrete actions and Botty shows an approval card. The proposal is bound to a random token Botty generates for that turn and sends only inside the prompt, so text the agent merely quotes (a file, a page, a log) can never mint a card. The card prints the exact text the approved run will receive (verbatim, including anything the message row above redacts, because that is what runs; a card minted by an older Botty that carries a minting time AND the turn token gets its scope derived once and stored, so it can print it too; a card without a token or without a recorded time cannot be shown fresh and cannot be approved, and a stored scope is never rewritten afterwards: if this build would derive a different text, the card is refused instead of executed). Clicking **Approve** runs one follow-up in a fresh, empty session whose prompt is that text (inside Botty's fixed wrapper and mode line) and nothing else from the conversation; **Deny** retires the card, so a refused proposal cannot be approved later.

| Layer | Guarantee |
|---|---|
| Prompt transport | The prompt and message text travel via stdin or an owner-only file (`0600`/`0700`); `argv` carries only attachment paths, approval ids, flags and the fixed engine directive |
| Learning | Compaction output is staged as proposals you approve one by one — nothing becomes memory or skill without review |
| Rendering | Agent text is plain text (no markdown/HTML), so crafted answers can't trigger remote loads or spoofed chrome |
| Memory files | Writable by any process running as you (`0600` owner-only) — staging is a review workflow, not integrity protection |
| Manual CLI | The shell verbs still take their payload as positional arguments (`ask QUERY`, `copy TEXT`, `add-memory TEXT`, `create-skill ...`), so a hand-typed invocation is visible in `ps`; the widget never uses those forms |
| Screen captures | Written `0600` inside a `0700` folder and pruned to the newest 20, so old desktops do not stay on disk |
| Approval | The card is minted only by a marker line carrying the turn's random token (the template in the prompt shows it); the card prints the exact executed text, which is that text plus Botty's fixed wrapper and mode line and nothing else from the conversation; the cap keeps whole actions (an action too long to fit is dropped, never truncated); one approval is good for one run, and a card older than 30 minutes must be asked for again |
| Non-Hermes engines | Refused while Sandbox Mode is on: only a Hermes turn can mint a card, and an approved card lifts Botty's refusal for that one run (OMP, OpenCode, Pi, Claude Code and Codex have their own permission model, get no `--yolo`, and OMP runs with its own `--allow-home` flag, which lets it write anywhere in your home folder during that turn); with Sandbox Mode off they run under that model |
| Sandbox Mode off | Turns run without `--yolo` (the engine keeps its own permission model) and no approval card is shown automatically; approving a proposal still starts one explicit bypass run |

## Docs

- [FIX_SUMMARY.md](FIX_SUMMARY.md) — what the context/compaction hardening changed and why
- [BUG_ANALYSIS.md](BUG_ANALYSIS.md) — the original failure analysis behind that fix

## Contributing

The backend tests are the `test_*.py` files **at the repository root** (there is no `tests/` directory). From the repo root:

```bash
python -m unittest discover -p 'test_*.py'   # every backend suite (security, compaction, preamble, clear-chat, cleanup, resource bounds, engine discovery, selection capture, dictation recording)
node test_model_sanitize.js   # Model.js sanitizer, pure JS, no Qt needed
node test_panel_capture_close.js   # Panel.qml close/late-reply/reopen consent harness (also run by the suite)
python3 tools/guard_sweep.py  # executable guard-deletion sweep for the capture binding and close consent (exit 0 = every guard deletion fails its named test)
./redeploy-botty.sh           # copy Panel.qml + botty_backend.py to the installed plugin and restart the shell
```

The suite redirects all state paths into temp dirs and creates them lazily, so it runs on a host with a read-only or missing `HOME`; one known environmental exception (`test_dictation_audio_not_in_world_writable_tmp` fails when the ambient temp dir is `/tmp` itself — the test's own scratch root lives there) is avoided by pointing `TMPDIR` anywhere else, e.g. `TMPDIR=/tmp/opencode` or any normal directory.

## Removal

```bash
omarchy plugin remove meviusisback.botty
```

This removes the plugin from the bar and deletes `~/.config/omarchy/plugins/meviusisback.botty/`. To also wipe Botty's own data (chat history, memories, captures):

```bash
rm -rf ~/.local/share/botty
```

Your Hermes profile (`~/.hermes/profiles/botty`) is a separate Hermes resource and is not touched; remove it manually for a full purge.

## License

MIT — see [LICENSE](LICENSE).
