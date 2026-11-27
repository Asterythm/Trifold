# Trifold

Trifold is a macOS menu bar app that groups two or three windows into adjustable, side-by-side columns on the current display and Space. Bring a group back together with the app switcher, or cycle through just its windows. The menu and settings are in Simplified Chinese.

## Install

Download the DMG from the [latest release](../../releases/latest), open it, and drag **Trifold** to **Applications**. Version 1.11 targets Apple Silicon and macOS 13 or later. The download is ad-hoc signed and has not been notarized by Apple. macOS may ask you to approve it under **System Settings → Privacy & Security** on first launch.

Open Trifold and enable it under **System Settings → Privacy & Security → Accessibility** so it can arrange windows and handle shortcuts.

## Use

| Default shortcut | Action |
| --- | --- |
| Control + Option + J | Group recently active windows, or dissolve the focused group |
| Option + Tab / Option + Shift + Tab | Move forward or backward within the group |
| Command + Tab / Command + Shift + Tab | Move between groups and other apps |
| Control + Option + ← / → | Adjust the divider. Hold to accelerate |
| Control + Option + Shift + ← / → | Swap the focused window with its neighbor, keeping its width |

Open **快捷键设置…** in the menu bar to change the bindings. The built-in CLI can change the same settings while Trifold is running.

```sh
cli=/Applications/Trifold.app/Contents/MacOS/Trifold
"$cli" shortcuts list
"$cli" shortcuts set swapLeft ctrl+opt+h swapRight ctrl+opt+l
"$cli" shortcuts reset swapLeft
```

Use `off` to disable a binding. Use `shortcuts reset` to restore all defaults.

## Build and test

On a Mac with Xcode Command Line Tools and Python 3, run the following from the repository root. The disk image is written to `dist/`.

```sh
python3 scripts/test.py
./scripts/package.sh
```

The activation-history check uses running app identities as fixtures. Run the checks in a signed-in macOS desktop session with at least three regular apps and one accessory app running.
