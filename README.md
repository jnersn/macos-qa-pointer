# macos-qa-pointer (`qa-pointer`)

A single-file, zero-dependency Swift CLI for **guarded mouse input** on macOS (system SDK only: AppKit, ApplicationServices, CoreGraphics). Built for AI-driven or scripted QA of native macOS apps where fail-closed safety matters.

## Threat model

**First requirement: run `qa-pointer` under an agent whose tool permissions allow invoking `qa-pointer` and nothing that compiles or runs arbitrary code.**

An agent with an unrestricted shell, `swiftc`, `python`, or `osascript` does not need `qa-pointer` — it could rebuild the binary with its own allowlist or post `CGEvent`s directly. The primary security boundary is the agent's own permission policy (for example, a dedicated QA profile that permits `qa-pointer` and read-only inspection commands while denying compilers, interpreters, and arbitrary shell execution).

Once the agent is restricted to calling `qa-pointer`, two additional layers close the remaining gaps:

1. **Compile-time target allowlist & protected install:** `install.sh --allow <bundle-id>` bakes the allowed bundle IDs directly into the binary. There is no runtime env-var override, and a binary compiled without `--allow` refuses all commands. For hardened setups, install to a root-owned directory (`sudo INSTALL_DIR=/usr/local/bin ./install.sh --allow ...`) or deny agent writes to `~/.local/bin` so the agent cannot replace the binary.
2. **Live fail-closed window guards:** Rechecked before every event and every drag step:
   - Exactly one running instance of the target bundle ID, not hidden, and **frontmost**
   - The named window (`--window`) belongs to the target, is a regular window (layer 0–8), and has not moved or resized
   - The topmost on-screen window at the target point is that window (refuses if obscured by another app, sheet, or dialog)
   - No system permission/auth prompt (`SecurityAgent`, `UserNotificationCenter`, `tccd`, etc.) or foreign high-level overlay intersects the window
   - If a guard fails mid-drag, the mouse button is released before exiting
   - Tolerates the target app's own AppKit drag preview (layer 500) only during an active drag
3. **Narrow capability surface:** No keyboard injection, no app activation, no shell execution, no screenshots, no Accessibility-tree access, and no automatic TCC prompts (verified statically by `tests/test_pointer.py`).

These are guardrails for a cooperative or permission-scoped agent, **not an OS sandbox**.

## Install

Requires macOS with Xcode or Command Line Tools (`swiftc`). At least one `--allow <bundle-id>` is required:

```sh
git clone https://github.com/jnersn/macos-qa-pointer.git macos-qa-pointer
macos-qa-pointer/install.sh --allow com.example.app
# Or multiple targets, installed root-owned so an agent cannot overwrite the binary:
sudo INSTALL_DIR=/usr/local/bin macos-qa-pointer/install.sh --allow com.example.app --allow com.example.app.debug
```

Default install location is `~/.local/bin/qa-pointer`.

## macOS Accessibility setup

- macOS attributes posted mouse events to the **terminal or runner app** that invokes `qa-pointer`. Grant **Accessibility** (`System Settings → Privacy & Security → Accessibility`) to that terminal/runner app.
- `qa-pointer` never triggers a TCC permission prompt automatically; run `qa-pointer status` to inspect `accessibility_trusted` and `post_event_access`.
- `install.sh` ad-hoc signs the binary with a stable identifier (`com.jnersn.qa-pointer`). Because rebuilding produces a new binary hash, if you granted Accessibility to the binary directly (rather than the parent terminal), you may need to re-grant it after rebuilding.

## Usage

When a single bundle ID is compiled in, `--bundle-id` is optional. When multiple bundle IDs are compiled in, pass `--bundle-id <id>` (it can only select from the compiled-in list):

```sh
qa-pointer status [--bundle-id com.example.app]
qa-pointer check  --window 4711 --x 120 --y 80
qa-pointer click  --window 4711 --x 120 --y 80 --dry-run
qa-pointer click  --window 4711 --x 120 --y 80 [--double] [--modifier none|cmd|shift|cmd+shift]
qa-pointer drag   --window 4711 --from-x 40 --from-y 60 --to-x 300 --to-y 60 [--steps 2..60] [--hold-ms 0..2000]
qa-pointer context-click --window 4711 --x 120 --y 80 [--method right|control]
qa-pointer menu-click --window 4711 --menu-window 4720 --x 20 --y 30
qa-pointer scroll --window 4711 --x 300 --y 200 --dy -5 [--dx 0]
```

All output is JSON on stdout. Coordinates are points relative to the top-left corner of `--window`. `--dry-run` validates everything and sends zero events (requires no Accessibility permission). `qa-pointer version` prints the compiled-in `allowed_targets`.

### Exit codes

- `0`: ok
- `2`: bad arguments, no compiled targets, disallowed bundle ID, or point out of bounds
- `3`: blocked (target not running/frontmost, or Accessibility / event posting not granted)
- `4`: refused by a safety guard (obscured, moved, system prompt or overlay visible)
- `5`: failed while posting events

## Tests

```sh
python3 -m unittest discover -s tests -v
```

Compiles `qa-pointer.swift` with `-D SELFTEST` (166 pure-logic checks against fake windows and a recording sink), tests `install.sh --allow`, verifies an unconfigured build refuses all commands, and runs static forbidden-capability checks. No test posts a real event.

MIT licensed.
