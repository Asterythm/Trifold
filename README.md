# Trifold

Trifold is a lightweight macOS menu bar app that groups two or three windows into adjustable, side-by-side columns on the current display and Space. Bring a group back together with the app switcher, or cycle through just its windows. The in-app menu and settings automatically adapt to English and Simplified Chinese based on your macOS system language.

## Quick Start

### Option 1: Download Release DMG
1. Download the DMG from the [latest release](../../releases/latest), open it, and drag **Trifold** to **Applications**.
2. Open **Trifold**. On first launch, the built-in onboarding window guides you through granting **Accessibility** permission (detected automatically as soon as you toggle it on), displays your core shortcuts, and lets you enable **Launch at Login** in one click.

> **Note on Gatekeeper**: Releases target Apple Silicon and macOS 13+, and are ad-hoc signed (not notarized by Apple). If macOS warns on first launch, approve Trifold under **System Settings → Privacy & Security**, or run `xattr -dr com.apple.quarantine /Applications/Trifold.app`.

### Option 2: One-Command Build & Install from Source
On any Mac (Apple Silicon or Intel) with Xcode Command Line Tools installed:

```sh
./scripts/install.sh
```

This builds `Trifold.app` for your Mac's architecture, installs it to `/Applications/Trifold.app`, and launches it right away.

> **Note on Accessibility after rebuilding**: Ad-hoc signing (`SIGN_IDENTITY=-`) generates a new code signature on every build, so macOS Privacy & Security (TCC) treats the rebuilt app as a new binary even if Trifold still appears toggled on. After reinstalling an ad-hoc build, remove Trifold from **System Settings → Privacy & Security → Accessibility** (`-`) and add it again (`+`), or build with a stable self-signed or Developer ID certificate:
> ```sh
> SIGN_IDENTITY="Your Signing Certificate" ./scripts/install.sh
> ```

## Default Shortcuts

| Default shortcut | Action |
| --- | --- |
| `⌃⌥J` (Control + Option + J) | Group recently active windows, or dissolve the focused group |
| `⌥Tab` / `⌥⇧Tab` | Move forward or backward within the group |
| `⌘Tab` / `⌘⇧Tab` | Move between groups (showing member app names) and other apps |
| `⌃⌥←` / `⌃⌥→` | Adjust the divider (hold to accelerate), or drag the seam with the mouse |
| `⌃⌥⇧←` / `⌃⌥⇧→` | Swap the focused window with its neighbor, keeping its width |

### Customizing Shortcuts & Startup
- Open **Shortcut Settings** (`⌘,`) from the menu bar to record new shortcuts interactively by pressing the key combination, disable a binding, or reset individual rows.
- Toggle **Launch at Login** directly from the menu bar or the onboarding guide.
- View all active global bindings anytime from the quick-reference submenu in the menu bar.
- The built-in CLI can inspect or update the same settings while Trifold is running:

```sh
cli=/Applications/Trifold.app/Contents/MacOS/Trifold
"$cli" shortcuts list
"$cli" shortcuts set swapLeft ctrl+opt+h swapRight ctrl+opt+l
"$cli" shortcuts reset swapLeft
```

Use `off` to disable a binding. Use `shortcuts reset` to restore all defaults.

## Build, Package, and Test

On a Mac with Xcode Command Line Tools and Python 3, run from the repository root:

```sh
python3 scripts/test.py
./scripts/package.sh
```

The disk image is written to `dist/` (set `ARCH=x86_64` or `ARCH=universal` to build Intel or Universal binaries).

The activation-history check uses running app identities as fixtures. Run the full suite in a signed-in macOS desktop session with at least three regular apps and one accessory app running, or pass `--headless` to skip it in CI.
