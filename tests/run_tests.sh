#!/bin/sh
# Sandbox test runner: builds one concatenated chunk (harness + service +
# scenarios) in a temporary directory and runs each scenario in a fresh Luau
# process. No real hardware commands are executed (mock noctalia records
# runAsync/runStream calls; tests complete callbacks manually).
#
# Usage: tests/run_tests.sh [ROOT]
#   ROOT is the plugin directory containing service.luau and lib/.
#   Default: asus-control/ in this checkout.
# Env: LUAU_BIN overrides the luau executable (default: `luau` on PATH).
# Note: the Luau CLI cannot resolve require("./lib/x.luau") with the .luau
# extension (Noctalia's loader can), so the sandbox copy rewrites those two
# require spellings to extensionless form. Production files are unchanged.
set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=${1:-"$HERE/../asus-control"}
LUAU_BIN=${LUAU_BIN:-luau}
TMPBASE=${TMPDIR:-/tmp}
if [ -z "${TMPDIR:-}" ] && [ -d /tmp/opencode ] && [ -w /tmp/opencode ]; then
  TMPBASE=/tmp/opencode
fi

SANDBOX=$(mktemp -d "$TMPBASE/asus-control-tests.XXXXXX") || exit 1
trap 'rm -rf "$SANDBOX"' EXIT INT TERM

mkdir -p "$SANDBOX/lib"
cp "$ROOT/service.luau" "$SANDBOX/service.luau" || exit 1
cp "$ROOT/lib/model.luau" "$SANDBOX/lib/model.luau" || exit 1
if [ -f "$ROOT/lib/power.luau" ]; then
  cp "$ROOT/lib/power.luau" "$SANDBOX/lib/power.luau" || exit 1
fi
sed -i 's#require("./lib/model.luau")#require("./lib/model")#g; s#require("./lib/power.luau")#require("./lib/power")#g' "$SANDBOX/service.luau"
cat "$HERE/harness.luau" "$SANDBOX/service.luau" "$HERE/scenarios.luau" > "$SANDBOX/main.luau"

SCENARIOS=${SCENARIOS:-"power_unit profile_cycle_failure_no_false_publish profile_fast_cycles_serialized_coalesced profile_discards_refresh_older_than_last_write kbd_upower_cycle_failure_no_false_publish aura_effect_cycle_failure_and_fast aura_brightness_cycle_failure power_unknown_profile supergfx_late_discovery upower_late_discovery_owner upower_device_added_discovers_battery upower_single_monitor_and_battery_replacement"}

pass=0
fail=0
failed=""
for scenario in $SCENARIOS; do
  echo "== $scenario"
  if "$LUAU_BIN" "$SANDBOX/main.luau" -a "$scenario"; then
    pass=$((pass + 1))
  else
    rc=$?
    echo "FAIL $scenario (exit $rc)"
    fail=$((fail + 1))
    failed="$failed $scenario"
  fi
done

echo "SUMMARY pass=$pass fail=$fail"
if [ -n "$failed" ]; then
  echo "FAILED:$failed"
fi
[ "$fail" -eq 0 ]
