# Runs inside of niri: sets the refresh rate, opens the launcher, and quits niri after it.

quit() {
  niri msg action quit --skip-confirmation
}
trap quit EXIT

if ! niri msg --json outputs | jq -e 'any(.[]; .current_mode != null)' >/dev/null; then
  echo "niri found no display that it can use." >"$OSU_PERF_PROBLEM"
  exit
fi

# niri takes the mode that the monitor prefers, which often is 60 Hz. Without a refresh rate,
# "mode" picks the highest one of that resolution. An output in the user's config stays as it is.
config="$HOME/.config/osu-perf/niri.kdl"
if ! grep -qsE '^[[:space:]]*output[[:space:]]' "$config"; then
  niri msg --json outputs |
    jq -r '.[] | select(.current_mode != null and (.is_custom_mode | not))
      | [.name, (.modes[.current_mode] | "\(.width)x\(.height)")] | @tsv' |
    while IFS=$'\t' read -r name mode; do
      niri msg output "$name" mode "$mode" </dev/null || true
    done
fi

# The frame pacer of the patched osu! is what this niri is for.
export OSU_PERF_LAUNCHER_DEFAULT_OSU="${OSU_PERF_LAUNCHER_DEFAULT_OSU:-source}"
export OSU_PERF_LAUNCHER_KEYS="$MOD+Enter terminal • Alt+Tab other window • $MOD+Shift+E quit niri • $MOD+Shift+/ all keys"

foot --app-id=osu-perf --title=osu-perf --maximized --font=monospace:size=14 --override=pad=24x24 \
  "$OSU_PERF" --hold "$@" || code=$?
# foot exits with the code of the launcher, or with 230 if foot itself failed.
if [ "${code:-0}" = 230 ]; then
  echo "The terminal did not start." >"$OSU_PERF_PROBLEM"
fi
