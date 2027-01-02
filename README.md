# Botty

**A lean desktop AI agent for the Omarchy bar.** Botty follows Omarchy's default coding agent (or runs Hermes directly), with screen context, file attachments, persistent memory, and a sandbox approval gate — right from the top bar.

## Features

- **Follows the Omarchy default agent.** Botty's default engine resolves `~/.config/omarchy/defaults/agent` at run time (`hermes`, `omp`, `opencode`, `pi`, `claude`, `codex`); Settings can promote the current runner to be the Omarchy default. Hermes is also selectable directly, with the Botty profile when installed and automatic fallback to the default profile when it is not.
- **Lean chat composer.** One-line input with action chips inside the same surface: Attach (file picker; right-click pastes a clipboard image), Screenshot (active-window capture), Context (active app, cwd, git branch), and Sandbox toggle.
- **Sandbox approval gate.** With Sandbox Mode on, writes are denied by Hermes's approval gate; the agent proposes a strict JSON plan (`exec` / `write_file` steps) and Botty shows an approval card rendered from that plan and bound to a per-turn token. One approval = one direct execution of exactly those steps in Botty (no shell interpretation, no agent run), valid for 30 minutes; it stops on the first failure and Deny retires the card.
- **Memories & skills.** View and delete stored memories (`MEMORY.md` / `USER.md`) and installed skills; add facts per user/system. They follow the active Hermes profile (botty profile if present, otherwise the default profile).
- **Settings.** Engine (Omarchy default / Hermes), Hermes model, Omarchy default agent, Sandbox mode with enforcement warnings, notification toggles, and test notification.
- **Light by design.** No polling timers: one `snapshot` call on open/changes, plus `FileView` watchers on `status.json`/`history.json`. Non-chat views are lazy-loaded. History is windowed and stores no raw engine output. JSON state is compact and atomically replaced.

## Install

1. Make sure the agent you want Botty to drive is installed (`hermes`, or whatever `~/.config/omarchy/defaults/agent` names). For the dedicated Hermes profile (optional):

```bash
hermes profile create botty
```

Without that profile Botty runs Hermes's default profile automatically and reads memories/skills from `~/.hermes/memories` and `~/.hermes/skills`.

2. Install the plugin:

```bash
omarchy plugin add https://github.com/meviusisback/botty --enable
```

3. Add keybinds to your Hyprland bindings (e.g. `~/.config/hypr/bindings.lua`), then `hyprctl reload`:

```lua
o.bind("SUPER + A", "Toggle Botty", "omarchy-shell -q meviusisback.botty toggle")
o.bind("SUPER + SHIFT + A", "Botty with window context", "omarchy-shell -q meviusisback.botty situationContext")
```

File-dialog rules for the floating picker:

```lua
o.window({ title = ".*Attach File.*" }, { float = true, center = true, size = { 740, 500 }, stay_focused = true })
```

## Usage

| Key / action | Does |
|---|---|
| `SUPER + A` | Toggle the popup, focused on the chat input |
| `SUPER + SHIFT + A` | Open with desktop context included |
| `Enter` | Send the prompt |
| `Escape` | Close the popup |
| `Attach` chip | Pick a file/image; right-click pastes a clipboard image |
| `Screenshot` chip | Attach the active window capture to the next prompt |
| `Context` chip | Include active app, cwd, git status and visible tools |
| `Sandbox` chip | Toggle Sandbox Mode |

IPC verbs on targets `meviusisback.botty` and `botty`: `open`, `close`, `toggle`, `refresh`, `ask`, `captureAndAsk`, `situationContext`, `captureScreenshot`, `attach`, `clear`.

Agent request timeout is `request_timeout_seconds` in `~/.local/share/botty/config.json` (default `600`).

## Requirements

| Dependency | Purpose |
|---|---|
| Omarchy 4.6.0+ (Hyprland + Quickshell) | Host desktop and shell widget |
| `hermes` CLI (or another configured Omarchy agent) | The agent engine Botty drives |
| Python 3 | Botty backend (standard library only; `python3 -m botty_backend`) |
| `grim` | Active-window screenshot |
| `hyprctl` | Hyprland window/workspace context and IPC fallback |
| `git` | Optional branch/status info in the Context chip |
| `wl-clipboard` (`wl-copy`/`wl-paste`) | Clipboard image attach and copy-out |
| `python3-gobject` + GTK 3 | Native file picker dialog |
| `notify-send` or `omarchy-notification-send` | Desktop notifications |

## Privacy & trust

- Prompts and message text travel over stdin or an owner-only (`0600`) query file; argv carries only paths, flags, ids, and the fixed engine directive.
- Agent answers render as **plain text** (no Markdown/HTML interpretation), so crafted output cannot load remote images or spoof chrome.
- Screen captures are written `0600` inside a `0700` folder and pruned to the newest 20.
- Attachment inspection refuses symlinks, kernel pseudo-files, credential stores, private keys, and files over 5 MB.
- The sandbox approval card publishes the exact plan bytes Botty executes directly (strict schema, canonical SHA-256 binding, re-extracted from the stored message before execution); per-turn tokens travel in the prompt and are stored in local history only to bind the card.
- Sandbox Mode is technically enforced only by Hermes; Botty refuses sandboxed runs on other agents and when the Hermes profile weakens or obscures its approval gate, and Settings shows the current enforcement status.
- Memory/skill writes are owner-only; memories live in the active Hermes profile.

## Configuration

Widget settings (Omarchy plugin settings UI, defaults from `manifest.json`):

| Key | Type | Default | Notes |
|---|---|---|---|
| `barDisplay` | `Icon` / `Status` / `Compact` | `Icon` | Glyph only; last-request snippet (or `APPROVE` while a card waits); or status word |
| `showStatusInBar` | boolean | `true` | Status colour and activity dot on the bar icon |

## Development

```bash
python3 -m unittest discover -p 'test_*.py'   # backend suite (profile fallback, snapshot/history, sandbox gate, engines, memories)
node test_model_sanitize.js                   # Model.js sanitizer, pure JS
qmllint -I /usr/share/omarchy/shell Panel.qml
omarchy plugin validate .
./redeploy-botty.sh                           # copy runtime files to the installed plugin + restart shell
```

## Removal

```bash
omarchy plugin remove meviusisback.botty
rm -rf ~/.local/share/botty
```

Hermes profiles under `~/.hermes/profiles/botty` are separate and left untouched.

## License

MIT — see [LICENSE](LICENSE).
