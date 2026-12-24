# Usage: osu-perf-with-compositor [--window] [OSU-PERF ARGS...]
# Starts niri on this text console with the launcher in it, and quits niri after the launcher.

window=0
case "${1:-}" in
  -h | --help)
    echo "Usage: osu-perf-with-compositor [--window] [OSU-PERF ARGS...]"
    echo "Starts the patched niri on a text console (Ctrl+Alt+F2), with osu-perf in it."
    echo "       --window   open niri as a window of this desktop, only to look at it"
    echo "Your own niri settings: ~/.config/osu-perf/niri.kdl"
    exit
    ;;
  --window)
    window=1
    shift
    ;;
esac

die() {
  printf 'osu-perf: %s\n' "$@" >&2
  exit 1
}

if [ "$window" = 0 ]; then
  if [ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]; then
    die "this starts a compositor of its own, so it must run outside of your desktop." \
      "Press Ctrl+Alt+F2, log in, and run it there. Ctrl+Alt+F1 (or F7) goes back to the desktop." \
      "To only look at it in a window, add --window."
  fi
  [[ "$(tty)" =~ ^/dev/tty[0-9]+$ ]] ||
    die "this must run on a text console, not over SSH. Press Ctrl+Alt+F2 and log in there."
fi
[ -e /run/opengl-driver ] ||
  die "there is no graphics driver in /run/opengl-driver." \
    "NixOS: set hardware.graphics.enable = true." \
    "Other systems: set up the GPU support of Home Manager (targets.genericLinux.gpu)."

# The system's Mesa needs a glibc and a libstdc++ at least as new as its own. With older ones, niri
# starts without a display.
store="/nix/store"
driver_version() {
  { cat /run/opengl-driver/lib/{libEGL_mesa.so.0,libgallium-*.so} 2>/dev/null || true; } |
    grep -aoE "$store/[a-z0-9]{32}-$1-[0-9]+(\.[0-9]+)+" | sed "s/.*-$1-//" | sort -Vu | tail -n 1
}
for package in "glibc $GLIBC" "gcc $GCC"; do
  read -r name version <<<"$package"
  driver="$(driver_version "$name")" || driver=""
  if [ "$(printf '%s\n' "$version" "$driver" | sort -V | tail -n 1)" != "$version" ]; then
    die "the graphics driver of this system needs $name $driver, but this niri was built with $version." \
      "On NixOS, build niri with the nixpkgs of the system:" \
      "  nix run --override-input nixpkgs nixpkgs github:rszyma/osu-perf-launcher#with-compositor"
  fi
done

niri validate --config "$NIRI_KDL" 2>/dev/null || {
  niri validate --config "$NIRI_KDL" || true
  die "the niri config has an error, see above. Is it in ~/.config/osu-perf/niri.kdl?"
}

log="${XDG_STATE_HOME:-$HOME/.local/state}/osu-perf-launcher/niri.log"
mkdir -p "${log%/*}"

# session.sh writes here why it could not show the launcher.
OSU_PERF_PROBLEM="$(mktemp)"
trap 'rm -f "$OSU_PERF_PROBLEM"' EXIT
export OSU_PERF_PROBLEM

export XDG_CURRENT_DESKTOP=niri XDG_SESSION_TYPE=wayland
# Without --session: that changes the environment of the whole login, also for a desktop that
# runs on another console.
echo "Starting niri. Its log: $log"
code=0
niri --config "$NIRI_KDL" -- "$SESSION" "$@" 2>"$log" || code=$?
if [ "$code" != 0 ]; then
  tail -n 15 "$log" >&2
  die "niri stopped with an error ($code). The full log: $log"
elif [ -s "$OSU_PERF_PROBLEM" ]; then
  tail -n 15 "$log" >&2
  die "$(cat "$OSU_PERF_PROBLEM") The full log: $log"
fi
