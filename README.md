# macos-qa-pointer (`qa-pointer`)

A single-file, zero-dependency Swift CLI for **guarded mouse input** on macOS (system SDK only: AppKit, ApplicationServices, CoreGraphics). Designed for AI-driven or scripted QA of native macOS apps where fail-closed safety matters.

## Safety model

- **Narrow scope:** Only posts left clicks, double clicks, Cmd/Shift-modified clicks, bounded drags, bounded scrolls, right/Control context clicks, and clicks inside an open context menu of the target app.
- **No hidden capabilities:** No keyboard injection, no app activation, no shell execution, no screenshots, no Accessibility-tree access, and no automatic TCC prompts (verified statically by `tests/test_pointer.py`).
- **Live guards rechecked before every event and drag step:**
  - Exactly one running instance of `--bundle-id`, not hidden, and **frontmost**
  - Named window (`--window`) belongs to the target, is a regular window (layer 0–8), and has not moved or resized
  - Topmost on-screen window at the target point is that window (refuses if obscured by another app, sheet, or dialog)
  - No system permission/auth prompt (`SecurityAgent`, `UserNotificationCenter`, `tccd`, etc.) or foreign high-level overlay intersects the window
  - If a guard fails mid-drag, the mouse button is released before exiting
  - Tolerates the target app's own AppKit drag preview (layer 500) only during an active drag
- **Optional target allowlist:** Set `QA_POINTER_ALLOWED_BUNDLE_IDS` (comma-separated) to lock the binary to specific bundle IDs.

## Install

Requires macOS with Xcode or Command Line Tools (`swiftc`).

```sh
git clone https://github.com/jnersn/macos-qa-pointer.git macos-qa-pointer
macos-qa-pointer/install.sh        # compiles & ad-hoc signs ~/.local/bin/qa-pointer
```

## Usage

```sh
qa-pointer status --bundle-id com.example.app
qa-pointer check  --bundle-id com.example.app --window 4711 --x 120 --y 80
qa-pointer click  --bundle-id com.example.app --window 4711 --x 120 --y 80 --dry-run
qa-pointer click  --bundle-id com.example.app --window 4711 --x 120 --y 80 [--double] [--modifier none|cmd|shift|cmd+shift]
qa-pointer drag   --bundle-id com.example.app --window 4711 --from-x 40 --from-y 60 --to-x 300 --to-y 60 [--steps 2..60] [--hold-ms 0..2000]
qa-pointer context-click --bundle-id com.example.app --window 4711 --x 120 --y 80 [--method right|control]
qa-pointer menu-click --bundle-id com.example.app --window 4711 --menu-window 4720 --x 20 --y 30
qa-pointer scroll --bundle-id com.example.app --window 4711 --x 300 --y 200 --dy -5 [--dx 0]
```

Set `QA_POINTER_BUNDLE_ID=com.example.app` to avoid passing `--bundle-id` on every call, and `QA_POINTER_ALLOWED_BUNDLE_IDS=com.example.app,com.example.app.debug` to enforce an allowlist.

All output is JSON on stdout. Coordinates are points relative to the top-left corner of `--window`. `--dry-run` validates everything and sends zero events (requires no Accessibility permission).

### Exit codes

- `0`: ok
- `2`: bad arguments, disallowed bundle ID, or point out of bounds
- `3`: blocked (target not running/frontmost, or Accessibility / event posting not granted)
- `4`: refused by a safety guard (obscured, moved, system prompt or overlay visible)
- `5`: failed while posting events

## Tests

```sh
python3 -m unittest discover -s tests -v
```

Compiles `qa-pointer.swift` with `-D SELFTEST` (pure logic tests against fake windows and a recording sink) plus static policy checks and read-only binary tests. No test posts a real event.

MIT licensed.
