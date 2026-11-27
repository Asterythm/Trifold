#!/usr/bin/env python3
"""Run native checks using the production Swift sources."""
import argparse
from pathlib import Path
import subprocess
import tempfile

parser = argparse.ArgumentParser(description="Run Trifold native Swift checks.")
parser.add_argument(
    "--headless",
    action="store_true",
    help="Skip GUI-session-dependent checks (AppActivationHistoryChecks) for headless CI.",
)
args = parser.parse_args()

root = Path(__file__).resolve().parents[1]
manager = ["L10n", "WindowLayout", "AppActivationHistory", "WindowManager"]
suites = {
    "AppActivationHistoryChecks": ["AppActivationHistory"],
    "DividerLayoutChecks": ["WindowLayout"],
    "GroupNavigationChecks": manager,
    "RecentLayoutChecks": manager,
    "WorkspaceGroupChecks": manager + ["WorkspaceGroups"],
    "WorkspaceDividerChecks": ["WindowLayout", "WorkspaceDividers"],
    "WorkspaceDividerKeyChecks": ["L10n", "ShortcutBindings", "WindowLayout", "WorkspaceDividerKeys"],
    "WorkspaceSwitcherChecks": ["L10n", "ShortcutBindings", "WorkspaceSwitcher"],
    "ShortcutBindingChecks": ["L10n", "ShortcutBindings", "ShortcutAPI", "WorkspaceSwitcher", "WindowLayout", "WorkspaceDividerKeys"],
}

if args.headless:
    suites.pop("AppActivationHistoryChecks", None)

with tempfile.TemporaryDirectory(prefix="trifold-checks-") as temporary:
    stage = Path(temporary)
    for name, modules in suites.items():
        sources = [root / "Sources" / "Trifold" / (module + ".swift") for module in modules]
        test = (root / "Tests" / (name + ".swift")).read_text()
        # Fixtures extend private types in the same source file.
        combined = stage / (name + ".swift")
        combined.write_text("\n".join(source.read_text() for source in sources) + "\n" + test)
        executable = stage / name
        flags = ["-parse-as-library"] if "@main" in test else []
        subprocess.run(["xcrun", "swiftc", *flags, combined, "-o", executable], check=True)
        subprocess.run([executable], check=True)
