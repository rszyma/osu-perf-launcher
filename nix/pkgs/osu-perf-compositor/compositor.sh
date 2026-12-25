# Usage: osu-perf-with-compositor [--window] [OSU-PERF ARGS...]
# Starts niri on this text console with the launcher in it, and quits niri after the launcher.

window=0
release_screen=()
kmscon_tty=""
exec 3>&1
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
  if [[ ! "$(tty)" =~ ^/dev/tty[0-9]+$ ]]; then
    # kmscon draws the console itself. Its script makes it release the screen for a program.
    if [ -n "${KMS_START_SCRIPT:-}" ] && command -v "$KMS_START_SCRIPT" >/dev/null; then
      release_screen=("$KMS_START_SCRIPT")
      kmscon_tty="/dev/tty${XDG_VTNR:-}"
      exec 3>/dev/tty
    else
      die "this must run on a text console, not over SSH or in tmux. Press Ctrl+Alt+F2 and log in there."
    fi
  fi
fi
# Whether the only GPUs are NVIDIA cards with NVIDIA's own driver, which Mesa cannot use.
only_nvidia() {
  local driver nvidia=1
  for driver in /sys/class/drm/card*/device/driver; do
    [ -e "$driver" ] || continue
    [ "$(basename "$(realpath "$driver")")" = nvidia ] || return 1
    nvidia=0
  done
  return "$nvidia"
}

# Programs from Nix look for the graphics driver there, but only NixOS has it. On other systems,
# niri gets the Mesa of its own nixpkgs, which is not downloaded unless it is needed.
if [ ! -e /run/opengl-driver ]; then
  [ ! -e /etc/NIXOS ] || die "there is no graphics driver. Set hardware.graphics.enable = true."
  ! only_nvidia ||
    die "the NVIDIA driver works here only with the GPU support of Home Manager:" \
      "https://github.com/nix-community/home-manager/blob/master/docs/manual/usage/gpu-non-nixos.md"
  roots="${XDG_STATE_HOME:-$HOME/.local/state}/osu-perf-launcher/gc-roots"
  mkdir -p "$roots"
  echo "Getting the graphics driver Mesa from Nix (a download of some hundred MB at the first start)."
  mesa="$(nix build --out-link "$roots/mesa" --print-out-paths "$SELF_FLAKE#mesa^out")" ||
    die "could not get the graphics driver, see above."
  export OSU_PERF_NIRI_MESA=1 # session.sh keeps the variables below from osu!
  export __EGL_VENDOR_LIBRARY_FILENAMES="$mesa/share/glvnd/egl_vendor.d/50_mesa.json"
  export GBM_BACKENDS_PATH="$mesa/lib/gbm" LIBGL_DRIVERS_PATH="$mesa/lib/dri"
fi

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
      "  nix run --override-input nixpkgs nixpkgs github:rszyma/osu-perf-launcher#tty"
  fi
done

niri validate --config "$NIRI_KDL" 2>/dev/null || {
  niri validate --config "$NIRI_KDL" || true
  die "the niri config has an error, see above. Is it in ~/.config/osu-perf/niri.kdl?"
}

log="${XDG_STATE_HOME:-$HOME/.local/state}/osu-perf-launcher/niri.log"
mkdir -p "${log%/*}"
: >"$log"

# session.sh writes here why it could not show the launcher.
OSU_PERF_PROBLEM="$(mktemp)"
exit_code="$(mktemp)"
trap 'rm -f "$OSU_PERF_PROBLEM" "$exit_code"' EXIT
export OSU_PERF_PROBLEM
# niri's Mod key is Alt in a window.
if [ "$window" = 1 ]; then export MOD=Alt; else export MOD=Super; fi

export XDG_CURRENT_DESKTOP=niri XDG_SESSION_TYPE=wayland
# Without --session: that changes the environment of the whole login, also for a desktop that
# runs on another console.
echo "Starting niri. Its log: $log"
# The script of kmscon does not pass the exit code on, so it goes through a file. The script talks
# to kmscon with escape sequences, so its output has to be the terminal.
# shellcheck disable=SC2016
"${release_screen[@]}" bash -c '
  log="$1" exit_code="$2" kmscon_tty="$3"
  shift 3
  niri "$@" 2>"$log"
  echo "$?" >"$exit_code"
  # After niri, logind resets the console, and gives it back to root as the last step. If kmscon
  # returns before that, the console can end up in graphics mode with automatic switching, and Linux
  # then ignores every switch to another tty.
  for _ in {1..50}; do
    [ -n "$kmscon_tty" ] && [ -O "$kmscon_tty" ] || break
    sleep 0.1
  done
' bash "$log" "$exit_code" "$kmscon_tty" --config "$NIRI_KDL" -- "$SESSION" "$@" >&3 3>&- || true
code="$(cat "$exit_code")"
code="${code:-1}"
if [ "$code" != 0 ]; then
  tail -n 15 "$log" >&2
  die "niri stopped with an error ($code). The full log: $log"
elif [ -s "$OSU_PERF_PROBLEM" ]; then
  tail -n 15 "$log" >&2
  die "$(cat "$OSU_PERF_PROBLEM") The full log: $log"
fi
