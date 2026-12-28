#!/usr/bin/env python3
"""Enforce the durable Claude Code settings: settings.json on ~/.claude/settings.json, and global-config.json
on ~/.claude.json, which holds the /config preferences Claude Code keeps outside settings.json (such as
leftArrowOpensAgents).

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

HERE = Path(__file__).resolve().parent
DURABLE = HERE / "settings.json"
MARKETPLACES = HERE / "marketplaces.json"
# Under CLAUDE_CONFIG_DIR (a second profile, e.g. a personal account in ~/.claude-private) Claude Code
# keeps both settings.json and .claude.json inside that directory; by default .claude.json sits in $HOME.
_config_dir = os.environ.get("CLAUDE_CONFIG_DIR")
# (durable keys, file they are enforced on)
TARGETS = [
    (DURABLE, (Path(_config_dir).expanduser() if _config_dir else Path.home() / ".claude") / "settings.json"),
    (
        HERE / "global-config.json",
        Path(_config_dir).expanduser() / ".claude.json" if _config_dir else Path.home() / ".claude.json",
    ),
]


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
    want = json.loads(DURABLE.read_text(encoding="utf-8"))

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

    drifted = False
    for durable, target in TARGETS:
        want = json.loads(durable.read_text(encoding="utf-8"))
        # utf-8 explicitly: ~/.claude.json carries Claude Code's own data, and the Windows default
        # codec would garble any non-ASCII text in it on the round trip
        have = json.loads(target.read_text(encoding="utf-8")) if target.exists() else {}
        diffs = drift(want, have)
        drifted = drifted or bool(diffs)

        if sys.argv[1] == "check":
            for d in diffs:
                print(f"drift: {target.name}: {d}", file=sys.stderr)
            continue

        if not diffs:
            print(f"{target}: durable settings already applied")
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=target.parent, prefix=f".{target.stem.lstrip('.')}.", suffix=".json")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(merge(want, have), f, indent=2, ensure_ascii=False)
            f.write("\n")
        os.replace(tmp, target)
        for d in diffs:
            print(f"set {target.name}: {d}")

    return 1 if sys.argv[1] == "check" and drifted else 0


if __name__ == "__main__":
    sys.exit(main())
