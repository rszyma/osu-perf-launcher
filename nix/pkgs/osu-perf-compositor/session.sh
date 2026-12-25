# Runs inside of niri: sets the refresh rate, opens the launcher on the fastest output, and quits
# niri after it.

# They are for niri. The launcher finds the driver for osu! itself, and an installed osu! uses the one
# of the system.
if [ -n "${OSU_PERF_NIRI_MESA:-}" ]; then
  unset OSU_PERF_NIRI_MESA __EGL_VENDOR_LIBRARY_FILENAMES GBM_BACKENDS_PATH LIBGL_DRIVERS_PATH
fi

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

# New windows open on the focused output, at first the one that niri sorts first, so focus the
# fastest one. osu! goes to fullscreen on SDL's first display, which is the largest one without
# the hint.
hz='.[] | select(.current_mode != null)
  | [.name, (.modes[.current_mode].refresh_rate / 1000 | round)] | @tsv'
mapfile -t outputs < <(niri msg --json outputs | jq -r "$hz")
if [ "${#outputs[@]}" -gt 1 ]; then
  focused="$(niri msg --json focused-output | jq -r '.name // empty')"
  if ! grep -qsE '^([^/]|/[^/])*focus-at-startup' "$config"; then
    best=0 fastest=""
    for output in "${outputs[@]}"; do
      IFS=$'\t' read -r name rate <<<"$output"
      if [ "$rate" -gt "$best" ] || { [ "$rate" = "$best" ] && [ "$name" = "$focused" ]; }; then
        best="$rate" fastest="$name"
      fi
    done
    niri msg action focus-monitor "$fastest" && focused="$fastest"
  fi
  export SDL_VIDEO_DISPLAY_PRIORITY="${SDL_VIDEO_DISPLAY_PRIORITY:-$focused}"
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
