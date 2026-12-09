#!/usr/bin/env bash
# Test harness for kvm-display. Runs against a fake xrandr and a fake USB sysfs
# tree, so it never touches the real displays.
set -uo pipefail

SCRIPT=$(cd "$(dirname "$0")" && pwd)/bin/kvm-display
PASS=0
FAIL=0
ROOT=""

check() {
  local name=$1 expected=$2 actual=$3
  if [ "$expected" = "$actual" ]; then
    PASS=$((PASS + 1))
    echo "  ok   $name"
  else
    FAIL=$((FAIL + 1))
    echo "  FAIL $name"
    echo "        expected: $expected"
    echo "        actual:   $actual"
  fi
}

# fixture <output>=<connected|disconnected>:<on|off> ... -- then usb <vendor>... to plug devices in
fixture() {
  ROOT=$(mktemp -d)
  mkdir -p "$ROOT/bin" "$ROOT/outputs" "$ROOT/usb"
  local spec
  for spec in "$@"; do
    echo "${spec#*=}" >"$ROOT/outputs/${spec%%=*}"
  done
  # A fake xrandr: --query prints the outputs; --output X --auto|--off flips X and is logged.
  cat >"$ROOT/bin/xrandr" <<FAKE
#!/usr/bin/env bash
dir="$ROOT/outputs"
if [ "\$1" = "--query" ]; then
  for f in "\$dir"/*; do
    IFS=: read -r conn power <"\$f"
    if [ "\$power" = on ]; then echo "\$(basename "\$f") \$conn 3840x2160+0+0 (normal)"; else echo "\$(basename "\$f") \$conn (normal)"; fi
  done
  exit 0
fi
out=""; act=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    --output) out=\$2; shift ;;
    --auto) act=on ;;
    --off) act=off ;;
  esac
  shift
done
[ -f "\$dir/\$out" ] || exit 1
IFS=: read -r conn power <"\$dir/\$out"
[ "\$act" = on ] && [ "\$conn" != connected ] && exit 1
echo "\$conn:\$act" >"\$dir/\$out"
echo "\$out \$act" >>"$ROOT/calls"
FAKE
  chmod +x "$ROOT/bin/xrandr"
  : >"$ROOT/calls"
}

usb() {
  local v n=0
  rm -rf "$ROOT/usb"/*
  for v in "$@"; do
    n=$((n + 1))
    mkdir -p "$ROOT/usb/dev$n"
    echo "$v" >"$ROOT/usb/dev$n/idVendor"
  done
}

run() {
  PATH="$ROOT/bin:$PATH" KVM_DISPLAY_USB_SYSFS="$ROOT/usb" "$SCRIPT" "$@" 2>/dev/null
}

state() { cat "$ROOT/outputs/$1"; }
wanted() { run status | sed -n 's/^wanted: //p'; }

echo "== what it wants, from USB alone"
fixture eDP-1=connected:on DP-2=connected:off
usb 05e3 1da0
check "KVM hub and dock present" docked "$(wanted)"
usb 1da0
check "dock present, KVM switched away" mobile "$(wanted)"
usb
check "no dock" hands-off "$(wanted)"
rm -rf "$ROOT"

echo "== docked: external on first, then the laptop panel off"
fixture eDP-1=connected:on DP-2=connected:off
run docked
check "exit status" 0 $?
check "external is on" connected:on "$(state DP-2)"
check "laptop panel is off" connected:off "$(state eDP-1)"
check "external was enabled before the panel went off" "DP-2 on" "$(head -1 "$ROOT/calls")"
rm -rf "$ROOT"

echo "== docked with no external connected: never blind"
fixture eDP-1=connected:on DP-2=disconnected:off
run docked
check "reports failure" 1 $?
check "laptop panel stays on" connected:on "$(state eDP-1)"
check "laptop panel was never turned off" 0 "$(grep -c '^eDP-1 off$' "$ROOT/calls")"
rm -rf "$ROOT"

echo "== mobile: the latched external goes off, the laptop panel comes on"
fixture eDP-1=connected:off DP-2=connected:on
run mobile
check "exit status" 0 $?
check "laptop panel is on" connected:on "$(state eDP-1)"
check "latched external is off" connected:off "$(state DP-2)"
rm -rf "$ROOT"

echo "== mobile also clears an output left lit after its monitor went away"
fixture eDP-1=connected:off DP-2=disconnected:on
run mobile
check "stale output is off" disconnected:off "$(state DP-2)"
rm -rf "$ROOT"

echo "== the other machine's names (NVIDIA primary) work the same"
fixture eDP-1-1=connected:on DP-0=connected:off HDMI-0=disconnected:off
run docked
check "external is on" connected:on "$(state DP-0)"
check "laptop panel is off" connected:off "$(state eDP-1-1)"
run mobile
check "back to the laptop panel" connected:on "$(state eDP-1-1)"
check "external off again" connected:off "$(state DP-0)"
rm -rf "$ROOT"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
