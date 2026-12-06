#!/usr/bin/env python3
"""Enforce the durable Claude Code settings in common/claude/settings.json on ~/.claude/settings.json.

  apply-settings.py check   exit 0 if every durable key already has its value, else list the drift and exit 1
  apply-settings.py apply   merge the durable keys in; every other key (model, effortLevel, anything Claude Code
                            writes itself) is left as it is
  apply-settings.py plugins print the plugin ids from enabledPlugins, one per line, so the installers do not
                            each carry their own copy of the list
  apply-settings.py marketplaces
                            print "<name> <source>" per line from marketplaces.json. A plugin can only be
                            installed from a registered marketplace, and registering one needs its source,
                            which the plugin id does not carry.

Nested objects merge key by key, so e.g. other entries in enabledPlugins survive.
"""

import json
import os
import sys
import tempfile
from pathlib import Path

DURABLE = Path(__file__).resolve().parent / "settings.json"
MARKETPLACES = Path(__file__).resolve().parent / "marketplaces.json"
TARGET = Path.home() / ".claude" / "settings.json"


def drift(want: dict, have: dict, prefix: str = "") -> list[str]:
    out = []
    for key, value in want.items():
        path = f"{prefix}{key}"
        if isinstance(value, dict) and isinstance(have.get(key), dict):
            out += drift(value, have[key], f"{path}.")
        elif have.get(key, object()) != value:
            out.append(f"{path}: {json.dumps(have.get(key))} -> {json.dumps(value)}")
    return out


def merge(want: dict, have: dict) -> dict:
    for key, value in want.items():
        if isinstance(value, dict) and isinstance(have.get(key), dict):
            merge(value, have[key])
        else:
            have[key] = value
    return have


def main() -> int:
    if len(sys.argv) != 2 or sys.argv[1] not in ("check", "apply", "plugins", "marketplaces"):
        print(__doc__, file=sys.stderr)
        return 2
    want = json.loads(DURABLE.read_text())

    # the enabled plugins are already named here, so this file stays the one place the
    # list lives and both installers read it from here rather than keeping a copy
    if sys.argv[1] == "plugins":
        for plugin in sorted(want.get("enabledPlugins", {})):
            print(plugin)
        return 0

    # kept beside the plugin list rather than in settings.json: Claude Code records a
    # marketplace there itself once registered, but writing that key by hand does not
    # register it, so this is input for the installers, not a durable setting
    if sys.argv[1] == "marketplaces":
        for name, source in sorted(json.loads(MARKETPLACES.read_text()).items()):
            print(f"{name} {source}")
        return 0

    have = json.loads(TARGET.read_text()) if TARGET.exists() else {}
    diffs = drift(want, have)

    if sys.argv[1] == "check":
        for d in diffs:
            print(f"drift: {d}", file=sys.stderr)
        return 1 if diffs else 0

    if not diffs:
        print(f"{TARGET}: durable settings already applied")
        return 0
    TARGET.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=TARGET.parent, prefix=".settings.", suffix=".json")
    with os.fdopen(fd, "w") as f:
        json.dump(merge(want, have), f, indent=2)
        f.write("\n")
    os.replace(tmp, TARGET)
    for d in diffs:
        print(f"set {d}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
